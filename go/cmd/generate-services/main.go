// generate-services reads openapi.json and generates Go service method files
// in go/pkg/fizzy/. It produces one file per service containing the method
// implementations derived from the OpenAPI operationIds.
//
// Usage: go run ./cmd/generate-services/
package main

import (
	"encoding/json"
	"fmt"
	"go/format"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// ---------------------------------------------------------------------------
// OpenAPI types (minimal, only what we need)
// ---------------------------------------------------------------------------

type OpenAPISpec struct {
	Paths      map[string]PathItem `json:"paths"`
	Components struct {
		Schemas map[string]json.RawMessage `json:"schemas"`
	} `json:"components"`
}

type PathItem map[string]json.RawMessage // method -> Operation (or other fields)

type Operation struct {
	OperationID string      `json:"operationId"`
	Parameters  []Parameter `json:"parameters"`
	RequestBody *struct {
		Content map[string]struct {
			Schema SchemaRef `json:"schema"`
		} `json:"content"`
	} `json:"requestBody"`
	Responses  map[string]ResponseDef `json:"responses"`
	Pagination *json.RawMessage       `json:"x-fizzy-pagination"`
	// NoContentSuccess is x-fizzy-no-content-success: the operation may also
	// succeed with 204 and an empty body, which carries no result.
	NoContentSuccess *NoContentSuccessTrait `json:"x-fizzy-no-content-success"`
}

// NoContentSuccessTrait is the x-fizzy-no-content-success extension: an
// operation whose result is optional, present on its documented success and
// absent on a 204 with an empty body. When says when the 204 comes.
type NoContentSuccessTrait struct {
	When string `json:"when"`
}

// PaginationTrait is the x-fizzy-pagination extension: the style of a
// paginated operation ("link" for Link rel="next" pagination).
type PaginationTrait struct {
	Style string `json:"style"`
}

type Parameter struct {
	Name     string `json:"name"`
	In       string `json:"in"`
	Required bool   `json:"required"`
	Schema   struct {
		Type string `json:"type"`
	} `json:"schema"`
}

// QueryParam represents a parsed query parameter for code generation.
type QueryParam struct {
	Name       string // original name from spec, e.g. "include_read"
	GoName     string // Go parameter name, e.g. "includeRead"
	SchemaType string // JSON schema type, e.g. "boolean", "string", "integer"
	Required   bool   // the operation requires it (a page sibling needs it only without a continuation)
}

type ResponseDef struct {
	Content map[string]struct {
		Schema SchemaRef `json:"schema"`
	} `json:"content"`
}

type SchemaRef struct {
	Ref string `json:"$ref"`
}

// ---------------------------------------------------------------------------
// Behavior model types
// ---------------------------------------------------------------------------

type BehaviorModel struct {
	Operations map[string]BehaviorEntry `json:"operations"`
}

type BehaviorEntry struct {
	Idempotent bool `json:"idempotent"`
	Retry      struct {
		Max         int             `json:"max"`
		BaseDelayMs int             `json:"base_delay_ms"`
		Backoff     string          `json:"backoff"`
		RetryOn     json.RawMessage `json:"retry_on"`
	} `json:"retry"`
}

// ---------------------------------------------------------------------------
// Parsed operation
// ---------------------------------------------------------------------------

type ParsedOp struct {
	OperationID     string
	HTTPMethod      string // GET, POST, PATCH, DELETE
	Path            string // raw path from spec
	PathParams      []string
	QueryParams     []QueryParam
	HasRequestBody  bool
	BodyRefName     string // e.g. "CreateBoardRequestContent"
	HasResponseData bool
	ResponseRefName string // e.g. "GetBoardResponseContent"
	ResponseGoType  string // e.g. "generated.Board" (resolved at parse time)
	ResponseIsList  bool   // true for []generated.Board
	HasPagination   bool
	PaginationStyle string // x-fizzy-pagination style, e.g. "link"
	NoRetry         bool   // true for non-POST operations with retry_on: null
	IdempotentPost  bool   // true for POST operations marked idempotent in behavior model
	// NoContentWhen is x-fizzy-no-content-success's when: non-empty, the
	// method returns a nil result and no error on a 204.
	NoContentWhen string
}

// SchemaDef is a minimal representation of a JSON Schema definition used
// to resolve response content schemas to Go type names.
type SchemaDef struct {
	Ref   string     `json:"$ref"`
	Type  string     `json:"type"`
	Items *SchemaDef `json:"items"`
}

// resolveRef extracts the last path component from a $ref string.
// e.g. "#/components/schemas/Board" -> "Board"
func resolveRef(ref string) string {
	parts := strings.Split(ref, "/")
	return parts[len(parts)-1]
}

// responseTypeName resolves a ResponseContent schema name to a Go type.
// Returns the Go type string (e.g. "generated.Board") and whether it's a list.
func responseTypeName(refName string, schemas map[string]json.RawMessage) (goType string, isList bool) {
	raw, ok := schemas[refName]
	if !ok {
		return "", false
	}
	var def SchemaDef
	if err := json.Unmarshal(raw, &def); err != nil {
		return "", false
	}
	if def.Type == "array" && def.Items != nil && def.Items.Ref != "" {
		return "generated." + resolveRef(def.Items.Ref), true
	}
	if def.Ref != "" {
		return "generated." + resolveRef(def.Ref), false
	}
	return "", false
}

// ---------------------------------------------------------------------------
// Service grouping
// ---------------------------------------------------------------------------

// operationServiceOverrides maps operationId to service name for operations
// whose service cannot be derived from suffix matching.
var operationServiceOverrides = map[string]string{
	"GetMyIdentity":             "Identity",
	"UpdateMyTimezone":          "Identity",
	"CreateDirectUpload":        "Uploads",
	"RedeemMagicLink":           "Sessions",
	"CompleteJoin":              "Sessions",
	"CompleteSignup":            "Sessions",
	"GetNotificationTray":       "Notifications",
	"BulkReadNotifications":     "Notifications",
	"DeleteCardImage":           "Cards",
	"ListBoardAccesses":         "Boards",
	"ListColumnCards":           "Cards",
	"ListActivities":            "Cards",
	"RequestEmailAddressChange": "Users",
	"ConfirmEmailAddressChange": "Users",
	"CreateUserDataExport":      "Users",
	"GetUserDataExport":         "Users",
	"ListWebhookDeliveries":     "Webhooks",

	// Access tokens (no account prefix)
	"ListAccessTokens":  "AccessTokens",
	"CreateAccessToken": "AccessTokens",
	"DeleteAccessToken": "AccessTokens",

	// Account settings, join codes, entropy, exports
	"GetAccountSettings":    "Account",
	"UpdateAccountSettings": "Account",
	"GetJoinCode":           "Account",
	"UpdateJoinCode":        "Account",
	"ResetJoinCode":         "Account",
	"UpdateAccountEntropy":  "Account",
	"CreateAccountExport":   "Account",
	"GetAccountExport":      "Account",

	// Board sub-resources
	"UpdateBoardInvolvement": "Boards",
	"UpdateBoardEntropy":     "Boards",
	"ListStreamCards":        "Boards",
	"ListPostponedCards":     "Boards",
	"ListClosedCards":        "Boards",

	// Column positioning
	"MoveColumnLeft":  "Columns",
	"MoveColumnRight": "Columns",

	// Card reading/publish
	"MarkCardRead":   "Cards",
	"MarkCardUnread": "Cards",

	// Search
	"SearchCards": "Search",

	// Notification settings
	"GetNotificationSettings":    "Notifications",
	"UpdateNotificationSettings": "Notifications",

	// User sub-resources
	"UpdateUserRole":         "Users",
	"DeleteUserAvatar":       "Users",
	"CreatePushSubscription": "Users",
	"DeletePushSubscription": "Users",
}

// serviceSuffixes is checked longest-first to map operationId to a service.
var serviceSuffixes = []struct {
	suffix  string
	service string
}{
	{"CommentReactions", "Reactions"},
	{"CommentReaction", "Reactions"},
	{"CardReactions", "Reactions"},
	{"CardReaction", "Reactions"},
	{"Notifications", "Notifications"},
	{"Notification", "Notifications"},
	{"Comments", "Comments"},
	{"Comment", "Comments"},
	{"Webhooks", "Webhooks"},
	{"Webhook", "Webhooks"},
	{"Columns", "Columns"},
	{"Column", "Columns"},
	{"Boards", "Boards"},
	{"Board", "Boards"},
	{"Cards", "Cards"},
	{"Card", "Cards"},
	{"Steps", "Steps"},
	{"Step", "Steps"},
	{"Users", "Users"},
	{"User", "Users"},
	{"Tags", "Tags"},
	{"Pins", "Pins"},
	{"Session", "Sessions"},
	{"Device", "Devices"},
}

func deriveServiceName(opID string) string {
	if svc, ok := operationServiceOverrides[opID]; ok {
		return svc
	}
	for _, entry := range serviceSuffixes {
		if strings.HasSuffix(opID, entry.suffix) {
			return entry.service
		}
	}
	log.Fatalf("cannot derive service for operationId %q", opID)
	return ""
}

// ---------------------------------------------------------------------------
// Method naming
// ---------------------------------------------------------------------------

// methodNameOverrides maps operationId -> Go method name for cases that don't
// follow simple prefix-stripping.
var methodNameOverrides = map[string]string{
	"GetMyIdentity":         "GetMyIdentity",
	"RedeemMagicLink":       "RedeemMagicLink",
	"CompleteJoin":          "CompleteJoin",
	"CompleteSignup":        "CompleteSignup",
	"DestroySession":        "Destroy",
	"DeleteCardImage":       "DeleteImage",
	"GetNotificationTray":   "GetTray",
	"BulkReadNotifications": "BulkRead",
	"ReadNotification":      "Read",
	"UnreadNotification":    "Unread",
	"CreateDirectUpload":    "CreateDirectUpload",
	"RegisterDevice":        "Register",
	"UnregisterDevice":      "Unregister",
	"DeactivateUser":        "Deactivate",
	"ActivateWebhook":       "Activate",
	"ListCardReactions":     "ListCard",
	"CreateCardReaction":    "CreateCard",
	"DeleteCardReaction":    "DeleteCard",
	"ListCommentReactions":  "ListComment",
	"CreateCommentReaction": "CreateComment",
	"DeleteCommentReaction": "DeleteComment",

	// Account service
	"GetAccountSettings":    "GetSettings",
	"UpdateAccountSettings": "UpdateSettings",
	"GetJoinCode":           "GetJoinCode",
	"UpdateJoinCode":        "UpdateJoinCode",
	"ResetJoinCode":         "ResetJoinCode",
	"UpdateAccountEntropy":  "UpdateEntropy",
	"CreateAccountExport":   "CreateExport",
	"GetAccountExport":      "GetExport",

	// Board sub-resources
	"UpdateBoardInvolvement": "UpdateInvolvement",
	"UpdateBoardEntropy":     "UpdateEntropy",
	"ListStreamCards":        "ListStream",
	"ListPostponedCards":     "ListPostponed",
	"ListClosedCards":        "ListClosed",

	// Column positioning
	"MoveColumnLeft":  "MoveLeft",
	"MoveColumnRight": "MoveRight",

	// Card reading/publish
	"MarkCardRead":   "MarkRead",
	"MarkCardUnread": "MarkUnread",

	// Search
	"SearchCards":     "Search",
	"ListColumnCards": "ListColumnCards",

	// Notification settings
	"GetNotificationSettings":    "GetSettings",
	"UpdateNotificationSettings": "UpdateSettings",

	// User sub-resources
	"UpdateUserRole":         "UpdateRole",
	"DeleteUserAvatar":       "DeleteAvatar",
	"CreatePushSubscription": "CreatePushSubscription",
	"DeletePushSubscription": "DeletePushSubscription",
}

// serviceResourceSuffixes maps service name to the suffix that should be
// stripped from the operationId to derive the method name. Plural form used
// for List operations is handled separately.
var serviceResourceSuffixes = map[string][]string{
	"AccessTokens":  {"AccessTokens", "AccessToken"},
	"Account":       {"Account"},
	"Boards":        {"Boards", "Board"},
	"Cards":         {"Cards", "Card"},
	"Columns":       {"Columns", "Column"},
	"Comments":      {"Comments", "Comment"},
	"Devices":       {"Devices", "Device"},
	"Identity":      {"Identity"},
	"Notifications": {"Notifications", "Notification"},
	"Pins":          {"Pins", "Pin"},
	"Reactions":     {"Reactions", "Reaction"},
	"Search":        {"Cards"},
	"Sessions":      {"Sessions", "Session"},
	"Steps":         {"Steps", "Step"},
	"Tags":          {"Tags", "Tag"},
	"Uploads":       {"Uploads", "Upload"},
	"Users":         {"Users", "User"},
	"Webhooks":      {"Webhooks", "Webhook"},
}

func deriveMethodName(opID, serviceName string) string {
	if name, ok := methodNameOverrides[opID]; ok {
		return name
	}
	suffixes, ok := serviceResourceSuffixes[serviceName]
	if ok {
		for _, suffix := range suffixes {
			if strings.HasSuffix(opID, suffix) {
				name := strings.TrimSuffix(opID, suffix)
				if name != "" {
					return name
				}
			}
		}
	}
	return opID
}

// routeRenderedPathOperations identifies operations whose request paths are
// rendered from the generated route table instead of an inline path template.
var routeRenderedPathOperations = map[string]bool{
	"UpdateMyTimezone": true,
}

// ---------------------------------------------------------------------------
// Client type determination
// ---------------------------------------------------------------------------

// accountIndependentServices are services that use *Client (not *AccountClient).
// Determined by: if ANY operation has {accountId} in path, it's account-scoped.
// Only services where NO operation has {accountId} use *Client.
//
// Exception: Devices has {accountId} in its paths but is declared on *Client
// in client.go. It takes accountID as an explicit method parameter instead.
var accountIndependentServices = map[string]bool{
	"AccessTokens": true,
	"Identity":     true,
	"Sessions":     true,
	"Devices":      true,
}

// isAccountScoped returns true if the service uses *AccountClient.
func isAccountScoped(serviceName string) bool {
	return !accountIndependentServices[serviceName]
}

// ---------------------------------------------------------------------------
// Path handling
// ---------------------------------------------------------------------------

// stripAccountPrefix removes /{accountId} from the beginning of a path
// since AccountClient prepends it automatically.
func stripAccountPrefix(path string) string {
	if strings.HasPrefix(path, "/{accountId}/") {
		return "/" + path[len("/{accountId}/"):]
	}
	if path == "/{accountId}" {
		return "/"
	}
	return path
}

var pathParamRe = regexp.MustCompile(`\{(\w+)\}`)

// goFormatPath converts an OpenAPI path like "/boards/{boardId}/columns/{columnId}"
// to a Go fmt.Sprintf template and returns the param names in order.
func goFormatPath(path string, skipParams map[string]bool) (fmtStr string, params []string) {
	fmtStr = pathParamRe.ReplaceAllStringFunc(path, func(match string) string {
		name := match[1 : len(match)-1]
		if skipParams[name] {
			return match // keep as-is (shouldn't happen after stripping)
		}
		params = append(params, name)
		return "%s"
	})
	return fmtStr, params
}

// snakeToCamel converts snake_case to camelCase.
// e.g. "include_read" -> "includeRead", "board_id" -> "boardId"
func snakeToCamel(s string) string {
	parts := strings.Split(s, "_")
	for i := 1; i < len(parts); i++ {
		if len(parts[i]) > 0 {
			parts[i] = strings.ToUpper(parts[i][:1]) + parts[i][1:]
		}
	}
	return strings.Join(parts, "")
}

// queryParamGoType returns the Go pointer type for a query parameter.
func queryParamGoType(schemaType string) string {
	switch schemaType {
	case "boolean":
		return "*bool"
	case "integer":
		return "*int64"
	default:
		return "*string"
	}
}

// queryParamFormatVerb returns the fmt verb for formatting a query param value.
func queryParamFormatVerb(schemaType string) string {
	switch schemaType {
	case "boolean":
		return "%t"
	case "integer":
		return "%d"
	default:
		return "%s"
	}
}

// paramToGoName converts camelCase param names to Go argument names.
// e.g. "boardId" -> "boardID", "cardNumber" -> "cardNumber"
func paramToGoName(name string) string {
	// Special cases for common ID suffixes
	if strings.HasSuffix(name, "Id") {
		return name[:len(name)-2] + "ID"
	}
	return name
}

// ---------------------------------------------------------------------------
// Request body type handling
// ---------------------------------------------------------------------------

// requestTypeName converts the schema $ref name to the Go type alias name.
// e.g. "CreateBoardRequestContent" -> "CreateBoardRequest"
func requestTypeName(refName string) string {
	// Strip "Content" suffix
	name := strings.TrimSuffix(refName, "Content")
	// Ensure "Request" suffix
	if !strings.HasSuffix(name, "Request") {
		name += "Request"
	}
	return name
}

// ---------------------------------------------------------------------------
// Service definition
// ---------------------------------------------------------------------------

type ServiceDef struct {
	Name       string
	Operations []ParsedOp
}

// ---------------------------------------------------------------------------
// Code generation
// ---------------------------------------------------------------------------

func generateServiceFile(svc ServiceDef) string {
	var buf strings.Builder

	buf.WriteString("// Code generated from openapi.json — DO NOT EDIT.\n")
	buf.WriteString("package fizzy\n\n")

	// Determine what imports we need
	needsFmt := false
	needsJSON := false
	needsGenerated := false
	needsURL := false
	needsHTTP := false

	for _, op := range svc.Operations {
		if op.NoContentWhen != "" {
			needsHTTP = true
		}
		if op.HasRequestBody || (op.HasResponseData && op.ResponseGoType != "") {
			needsGenerated = true
		}
		// json.RawMessage fallback: HasResponseData but no resolved Go type
		if op.HasResponseData && op.ResponseGoType == "" && op.HTTPMethod != "DELETE" {
			needsJSON = true
		}
		// Path arguments render through renderPath; only query params need fmt.
		isPaginatedList := op.HasPagination && strings.HasPrefix(
			deriveMethodName(op.OperationID, svc.Name), "List")
		if !isPaginatedList && len(op.QueryParams) > 0 {
			needsFmt = true
			if queryParamsNeedURLEscape(op.QueryParams) {
				needsURL = true
			}
		}
	}

	if needsFmt || needsJSON || needsGenerated || needsURL || needsHTTP {
		buf.WriteString("import (\n")
		buf.WriteString("\t\"context\"\n")
		if needsJSON {
			buf.WriteString("\t\"encoding/json\"\n")
		}
		if needsFmt {
			buf.WriteString("\t\"fmt\"\n")
		}
		if needsHTTP {
			buf.WriteString("\t\"net/http\"\n")
		}
		if needsURL {
			buf.WriteString("\t\"net/url\"\n")
		}
		if needsGenerated {
			buf.WriteString("\n\t\"github.com/basecamp/fizzy-sdk/go/pkg/generated\"\n")
		}
		buf.WriteString(")\n")
	} else {
		buf.WriteString("import (\n")
		buf.WriteString("\t\"context\"\n")
		buf.WriteString(")\n")
	}

	// Sort operations for stable output
	ops := make([]ParsedOp, len(svc.Operations))
	copy(ops, svc.Operations)
	sort.Slice(ops, func(i, j int) bool {
		return ops[i].OperationID < ops[j].OperationID
	})

	for _, op := range ops {
		buf.WriteString("\n")
		buf.WriteString(generateMethod(svc.Name, op))
		if hasPageSibling(op) {
			buf.WriteString("\n")
			buf.WriteString(generatePageSibling(svc.Name, op))
		}
	}

	return buf.String()
}

func generateMethod(serviceName string, op ParsedOp) string {
	var buf strings.Builder

	methodName := deriveMethodName(op.OperationID, serviceName)
	accountScoped := isAccountScoped(serviceName)

	// Compute the Go path
	path := op.Path
	if accountScoped {
		path = stripAccountPrefix(path)
	}

	// For Devices service: it's on *Client but has {accountId} in path.
	// Keep {accountId} in the path and include it as a parameter.
	skipParams := map[string]bool{}
	if accountScoped {
		skipParams["accountId"] = true
	}

	fmtStr, pathParamNames := goFormatPath(path, skipParams)
	hasFormatParams := len(pathParamNames) > 0

	// Build Go parameter names
	goParams := make([]string, 0, len(pathParamNames)+2)
	for _, p := range pathParamNames {
		goParams = append(goParams, paramToGoName(p))
	}

	// Determine return type and signature
	returnsData := op.HasResponseData
	isDelete := op.HTTPMethod == "DELETE"

	// Overrides: DELETE always returns (*Response, error) for safety
	if isDelete {
		returnsData = false
	}

	// Build method signature
	params := methodParams(serviceName, op)
	sigParams := make([]string, 0, len(params)+1)
	sigParams = append(sigParams, "ctx context.Context")
	for _, p := range params {
		sigParams = append(sigParams, p.Name+" "+p.Type)
	}
	isPaginatedList := isPaginatedListMethod(serviceName, op)

	var returnType string
	if returnsData && op.ResponseGoType != "" {
		if op.ResponseIsList {
			returnType = fmt.Sprintf("([]%s, *Response, error)", op.ResponseGoType)
		} else {
			returnType = fmt.Sprintf("(*%s, *Response, error)", op.ResponseGoType)
		}
	} else if returnsData {
		returnType = "(json.RawMessage, *Response, error)"
	} else {
		returnType = "(*Response, error)"
	}

	receiver := "s *" + serviceName + "Service"

	// Generate doc comment
	buf.WriteString(generateDocComment(methodName, serviceName, op))

	// Method signature
	fmt.Fprintf(&buf, "func (%s) %s(%s) %s {\n",
		receiver, methodName, strings.Join(sigParams, ", "), returnType)

	// Method body
	if isPaginatedList {
		buf.WriteString(generatePaginatedListBody(op, fmtStr, goParams))
	} else {
		buf.WriteString(generateMethodBody(op, fmtStr, hasFormatParams, pathParamNames, goParams, returnsData))
	}

	buf.WriteString("}\n")
	return buf.String()
}

// goParam is one parameter of a generated method, after ctx.
type goParam struct {
	Name string
	Type string
}

// isPaginatedListMethod reports whether op is generated with the path-string
// pattern: a paginated operation whose method name starts with "List".
func isPaginatedListMethod(serviceName string, op ParsedOp) bool {
	return op.HasPagination && strings.HasPrefix(deriveMethodName(op.OperationID, serviceName), "List")
}

// methodParams returns the parameters of op's generated method after ctx, in
// order. Both the method and its page sibling are built from it, so the
// sibling's arguments are the list method's, plus a continuation.
func methodParams(serviceName string, op ParsedOp) []goParam {
	path := op.Path
	skipParams := map[string]bool{}
	if isAccountScoped(serviceName) {
		path = stripAccountPrefix(path)
		skipParams["accountId"] = true
	}
	_, pathParamNames := goFormatPath(path, skipParams)

	params := make([]goParam, 0, len(pathParamNames)+len(op.QueryParams)+2)
	for _, p := range pathParamNames {
		params = append(params, goParam{Name: paramToGoName(p), Type: "string"})
	}

	// For paginated List methods, use the path-string pattern, after any path
	// params (e.g. ListComments needs cardNumber). Query parameters are only
	// for the other operations; paginated lists carry them in the path string.
	if isPaginatedListMethod(serviceName, op) {
		params = append(params, goParam{Name: "path", Type: "string"})
	} else {
		for _, qp := range op.QueryParams {
			params = append(params, goParam{Name: qp.GoName, Type: queryParamGoType(qp.SchemaType)})
		}
	}

	if op.HasRequestBody && op.BodyRefName != "" {
		params = append(params, goParam{Name: "req", Type: "*generated." + requestTypeName(op.BodyRefName)})
	}
	return params
}

// ---------------------------------------------------------------------------
// Page siblings (README, "Single-page reads")
// ---------------------------------------------------------------------------

// hasPageSibling reports whether op gets a page sibling: a GET whose
// x-fizzy-pagination style is "link" and whose response is a typed list.
func hasPageSibling(op ParsedOp) bool {
	return op.PaginationStyle == "link" && op.HTTPMethod == "GET" &&
		op.ResponseIsList && op.ResponseGoType != ""
}

// pageSiblingName is the page sibling's method name: the list method's name
// with "Page" appended.
func pageSiblingName(serviceName string, op ParsedOp) string {
	return deriveMethodName(op.OperationID, serviceName) + "Page"
}

// checkPageSiblings refuses generation when a page sibling's name collides
// with any other method of its service, generated method or sibling. Every
// name is collected before any is compared, so the result does not depend on
// the order operations are emitted in.
func checkPageSiblings(services map[string]*ServiceDef) error {
	names := make([]string, 0, len(services))
	for name := range services {
		names = append(names, name)
	}
	sort.Strings(names)

	for _, svcName := range names {
		svc := services[svcName]
		methods := map[string]string{}
		for _, op := range svc.Operations {
			methods[deriveMethodName(op.OperationID, svcName)] = op.OperationID
		}
		siblings := map[string]string{}
		ops := make([]ParsedOp, len(svc.Operations))
		copy(ops, svc.Operations)
		sort.Slice(ops, func(i, j int) bool { return ops[i].OperationID < ops[j].OperationID })
		for _, op := range ops {
			if !hasPageSibling(op) {
				continue
			}
			sibling := pageSiblingName(svcName, op)
			if other, ok := methods[sibling]; ok {
				return fmt.Errorf("%sService: page sibling %s of %s collides with the method %s generates",
					svcName, sibling, op.OperationID, other)
			}
			if other, ok := siblings[sibling]; ok {
				return fmt.Errorf("%sService: page sibling %s of %s collides with the page sibling of %s",
					svcName, sibling, op.OperationID, other)
			}
			siblings[sibling] = op.OperationID
		}
	}
	return nil
}

// generatePageSibling emits op's page sibling: the list method's arguments
// plus a continuation, returning one *Page of the list's item type.
func generatePageSibling(serviceName string, op ParsedOp) string {
	var buf strings.Builder

	methodName := deriveMethodName(op.OperationID, serviceName)
	sibling := pageSiblingName(serviceName, op)
	params := methodParams(serviceName, op)
	hasPath := isPaginatedListMethod(serviceName, op)

	sigParams := make([]string, 0, len(params)+2)
	sigParams = append(sigParams, "ctx context.Context")
	callArgs := make([]string, 0, len(params)+1)
	callArgs = append(callArgs, "ctx")
	for _, p := range params {
		sigParams = append(sigParams, p.Name+" "+p.Type)
		callArgs = append(callArgs, p.Name)
	}
	sigParams = append(sigParams, "continuation string")

	// The walk's required query parameters. Each is a pointer in both
	// signatures, so optional in the sibling's; the sibling needs it only for
	// the first page, where the walk's own request carries it.
	var required []QueryParam
	if !hasPath {
		for _, qp := range op.QueryParams {
			if qp.Required {
				required = append(required, qp)
			}
		}
	}
	var pathArgs []string
	for _, p := range params {
		if p.Type == "string" {
			pathArgs = append(pathArgs, p.Name)
		}
	}
	builtFrom := "this call's account"
	if !isAccountScoped(serviceName) {
		builtFrom = "this call"
	}
	if len(pathArgs) > 0 {
		builtFrom += " and " + joinWords(pathArgs)
	}

	fmt.Fprintf(&buf, "// %s reads one page of what %s reads: exactly one request, that page's\n", sibling, methodName)
	buf.WriteString("// items, and a continuation for the page after it (README, \"Single-page\n")
	buf.WriteString("// reads\"). An empty continuation means the first page: the request\n")
	fmt.Fprintf(&buf, "// %s sends. A non-empty continuation, a previous Page.Next, is fetched\n", methodName)
	buf.WriteString("// verbatim, its own query standing in for any filters. It must be an\n")
	buf.WriteString("// absolute URL on the client's base-URL origin whose path is the path of\n")
	fmt.Fprintf(&buf, "// the first page's request, built from %s (query aside):\n", builtFrom)
	buf.WriteString("// a continuation whose path is not the one these arguments build (another\n")
	fmt.Fprintf(&buf, "// list, operation or account) is refused. %s fails either way with a\n", sibling)
	buf.WriteString("// usage error before any request.\n")
	if len(required) > 0 {
		names := make([]string, len(required))
		for i, qp := range required {
			names[i] = qp.GoName
		}
		verb := "is"
		if len(names) > 1 {
			verb = "are"
		}
		ignored := "it is"
		if len(names) > 1 {
			ignored = "they are"
		}
		fmt.Fprintf(&buf, "// %s %s required only without a continuation: nil there is a usage error\n", joinWords(names), verb)
		fmt.Fprintf(&buf, "// before any request; with a continuation %s ignored.\n", ignored)
	}
	if hasPath {
		buf.WriteString("// path must be an API path, not an absolute URL, continuation or not: a URL\n")
		buf.WriteString("// is read only as a continuation, whose origin and path are checked.\n")
	}

	clientExpr := "s.client"
	if isAccountScoped(serviceName) {
		clientExpr = "s.client.parent"
	}
	itemType := op.ResponseGoType

	fmt.Fprintf(&buf, "func (s *%sService) %s(%s) (*Page[%s], error) {\n",
		serviceName, sibling, strings.Join(sigParams, ", "), itemType)
	if hasPath {
		buf.WriteString("\tif err := checkPagePath(path); err != nil {\n\t\treturn nil, err\n\t}\n")
	}
	for _, qp := range required {
		fmt.Fprintf(&buf, "\tif continuation == \"\" && %s == nil {\n", qp.GoName)
		fmt.Fprintf(&buf, "\t\treturn nil, ErrUsage(%q)\n", sibling+": "+qp.GoName+" is required without a continuation")
		buf.WriteString("\t}\n")
	}
	if op.NoRetry {
		buf.WriteString("\tctx = WithNoRetry(ctx)\n")
	}
	// The whole page read is the list operation's, so a continuation request
	// names it to hooks and an executor as the first page's request does.
	fmt.Fprintf(&buf, "\treturn readPage(withOperation(ctx, %q), %s, continuation, func(ctx context.Context) ([]%s, *Response, error) {\n",
		op.OperationID, clientExpr, itemType)
	fmt.Fprintf(&buf, "\t\treturn s.%s(%s)\n", methodName, strings.Join(callArgs, ", "))
	buf.WriteString("\t})\n")
	buf.WriteString("}\n")
	return buf.String()
}

// joinWords joins names as prose: "a", "a and b", "a, b and c".
func joinWords(names []string) string {
	if len(names) <= 1 {
		return strings.Join(names, "")
	}
	return strings.Join(names[:len(names)-1], ", ") + " and " + names[len(names)-1]
}

func generateDocComment(methodName, serviceName string, op ParsedOp) string {
	// Generate a brief doc comment based on the HTTP method and operation
	var action string
	var verb string
	switch {
	case strings.HasPrefix(methodName, "List"):
		action = "returns"
		verb = "List"
	case strings.HasPrefix(methodName, "Get"):
		action = "returns"
		verb = "Get"
	case strings.HasPrefix(methodName, "Create"):
		action = "creates"
		verb = "Create"
	case strings.HasPrefix(methodName, "Update"):
		action = "updates"
		verb = "Update"
	case strings.HasPrefix(methodName, "Delete"):
		action = "deletes"
		verb = "Delete"
	default:
		action = "performs the " + methodName + " operation on"
		verb = ""
	}

	resource := camelToWords(strings.TrimSuffix(serviceName, "s"))

	// If the method name has a suffix beyond the verb (e.g. DeleteImage, GetTray),
	// use that suffix as the resource name for a more specific doc comment.
	// Skip when:
	// - the remainder is just the service resource, or only mentions it incidentally
	//   (e.g. GetMyIdentity, CreateDirectUpload)
	// - the remainder is a top-level resource name (e.g. CreateCard in ReactionsService
	//   creates a reaction, not a card)
	if verb != "" {
		remainder := strings.TrimPrefix(methodName, verb)
		svcSingular := strings.TrimSuffix(serviceName, "s")
		if remainder != "" && !isSimplePlural(remainder, serviceName) && !isTopLevelResource(remainder) {
			switch {
			case strings.HasPrefix(remainder, svcSingular) && remainder != svcSingular:
				resource = camelToWords(remainder)
			case !strings.Contains(remainder, svcSingular):
				resource = camelToWords(remainder)
			}
		}
	}

	article := indefiniteArticle(resource)

	var comment string
	switch {
	case strings.HasPrefix(methodName, "List"):
		comment = fmt.Sprintf("// %s %s %s.", methodName, action, smartPlural(resource, serviceName, op))
	default:
		// For uncountable nouns and possessive resources, skip the article.
		if isUncountable(resource, serviceName) || strings.HasPrefix(resource, "my ") {
			comment = fmt.Sprintf("// %s %s %s.", methodName, action, resource)
		} else {
			comment = fmt.Sprintf("// %s %s %s %s.", methodName, action, article, resource)
		}
	}

	if op.NoContentWhen != "" {
		comment += fmt.Sprintf("\n// Returns no %s (nil) when %s.", camelToWords(strings.TrimPrefix(op.ResponseGoType, "generated.")), op.NoContentWhen)
	}

	return comment + "\n"
}

func generatePaginatedListBody(op ParsedOp, fmtStr string, goParams []string) string {
	var buf strings.Builder

	if len(goParams) > 0 {
		// Paginated list with path params: render the default path, each
		// argument escaped as one segment.
		fmt.Fprintf(&buf, "\tif path == \"\" {\n\t\tvar err error\n\t\tif path, err = renderPath(%q, %q, %s); err != nil {\n\t\t\treturn nil, nil, err\n\t\t}\n\t}\n",
			op.OperationID, fmtStr, strings.Join(goParams, ", "))
	} else {
		fmt.Fprintf(&buf, "\tif path == \"\" {\n\t\tpath = %q\n\t}\n", fmtStr)
	}
	// The operation id rides ctx, for an executor (ExecutorRequest.OperationID).
	fmt.Fprintf(&buf, "\tresp, err := s.client.Get(withOperation(ctx, %q), path)\n", op.OperationID)
	buf.WriteString("\tif err != nil {\n\t\treturn nil, nil, err\n\t}\n")
	buf.WriteString(generateUnmarshalReturn(op))

	return buf.String()
}

func generateUnmarshalReturn(op ParsedOp) string {
	var buf strings.Builder
	if op.ResponseGoType == "" {
		// Fallback to raw return (shouldn't happen for typed ops)
		buf.WriteString("\treturn resp.Data, resp, nil\n")
		return buf.String()
	}
	if op.ResponseIsList {
		elementType := strings.TrimPrefix(op.ResponseGoType, "generated.")
		fmt.Fprintf(&buf, "\tvar result []generated.%s\n", elementType)
		buf.WriteString("\tif err := resp.UnmarshalData(&result); err != nil {\n\t\treturn nil, resp, err\n\t}\n")
		buf.WriteString("\treturn result, resp, nil\n")
	} else {
		if op.NoContentWhen != "" {
			// A 204 is this operation's other success: no result, and no
			// decode of the empty body into a zero value.
			buf.WriteString("\tif resp.StatusCode == http.StatusNoContent {\n\t\treturn nil, resp, nil\n\t}\n")
		}
		fmt.Fprintf(&buf, "\tvar result %s\n", op.ResponseGoType)
		buf.WriteString("\tif err := resp.UnmarshalData(&result); err != nil {\n\t\treturn nil, resp, err\n\t}\n")
		buf.WriteString("\treturn &result, resp, nil\n")
	}
	return buf.String()
}

// checkNoContentSuccess refuses x-fizzy-no-content-success where the
// generated method could not return an absent result: an empty when, a
// DELETE (already result-less), a list, a paginated read, or an operation with
// no typed result.
func checkNoContentSuccess(op ParsedOp, trait *NoContentSuccessTrait) error {
	switch {
	case strings.TrimSpace(trait.When) == "":
		return fmt.Errorf("when is empty")
	case op.HTTPMethod == "DELETE":
		return fmt.Errorf("a DELETE returns no result to make optional")
	case !op.HasResponseData || op.ResponseGoType == "":
		return fmt.Errorf("no typed result to make optional")
	case op.ResponseIsList:
		return fmt.Errorf("a list result can't be absent")
	case op.HasPagination:
		return fmt.Errorf("a paginated read can't be absent")
	}
	return nil
}

func generateQueryStringBlock(queryParams []QueryParam) string {
	var buf strings.Builder
	buf.WriteString("\tsep := \"?\"\n")
	for _, qp := range queryParams {
		fmt.Fprintf(&buf, "\tif %s != nil {\n", qp.GoName)
		if qp.SchemaType == "string" || (qp.SchemaType != "boolean" && qp.SchemaType != "integer") {
			// String params need URL encoding
			fmt.Fprintf(&buf, "\t\tpath += fmt.Sprintf(\"%s%s=%s\", sep, url.QueryEscape(*%s))\n",
				"%s", qp.Name, "%s", qp.GoName)
		} else {
			fmt.Fprintf(&buf, "\t\tpath += fmt.Sprintf(\"%s%s=%s\", sep, *%s)\n",
				"%s", qp.Name, queryParamFormatVerb(qp.SchemaType), qp.GoName)
		}
		buf.WriteString("\t\tsep = \"&\"\n")
		buf.WriteString("\t}\n")
	}
	return buf.String()
}

// queryParamsNeedURLEscape returns true if any query param requires url.QueryEscape.
func queryParamsNeedURLEscape(queryParams []QueryParam) bool {
	for _, qp := range queryParams {
		if qp.SchemaType == "string" || (qp.SchemaType != "boolean" && qp.SchemaType != "integer") {
			return true
		}
	}
	return false
}

func routeParamsLiteral(pathParamNames []string, goParams []string) string {
	if len(pathParamNames) == 0 {
		return "nil"
	}
	pairs := make([]string, len(pathParamNames))
	for i, name := range pathParamNames {
		pairs[i] = fmt.Sprintf("%q: %s", name, goParams[i])
	}
	return "map[string]string{" + strings.Join(pairs, ", ") + "}"
}

// errReturn is the return statement handing err back from a generated method.
func errReturn(returnsData bool) string {
	if returnsData {
		return "return nil, nil, err"
	}
	return "return nil, err"
}

func routeErrorReturn(op ParsedOp, returnsData bool) string {
	errExpr := fmt.Sprintf("ErrUsage(%q)", "missing generated route for "+op.OperationID)
	if returnsData {
		return "return nil, nil, " + errExpr
	}
	return "return nil, " + errExpr
}

func generateMethodBody(op ParsedOp, fmtStr string, hasFormatParams bool, pathParamNames []string, goParams []string, returnsData bool) string {
	var buf strings.Builder

	hasQueryParams := len(op.QueryParams) > 0

	// Build path expression
	var pathExpr string
	if routeRenderedPathOperations[op.OperationID] {
		if len(goParams) > 0 {
			fmt.Fprintf(&buf, "\tif err := checkPathParams(%q, %s); err != nil {\n\t\t%s\n\t}\n",
				op.OperationID, strings.Join(goParams, ", "), errReturn(returnsData))
		}
		fmt.Fprintf(&buf, "\tpath, ok := URLPathByOperation(%q, %s)\n", op.OperationID, routeParamsLiteral(pathParamNames, goParams))
		fmt.Fprintf(&buf, "\tif !ok {\n\t\t%s\n\t}\n", routeErrorReturn(op, returnsData))
		pathExpr = "path"
	} else if hasFormatParams {
		// Each path argument is escaped as one segment, and a value that
		// cannot be one is refused before anything is sent.
		fmt.Fprintf(&buf, "\tpath, err := renderPath(%q, %q, %s)\n", op.OperationID, fmtStr, strings.Join(goParams, ", "))
		fmt.Fprintf(&buf, "\tif err != nil {\n\t\t%s\n\t}\n", errReturn(returnsData))
		if hasQueryParams {
			buf.WriteString(generateQueryStringBlock(op.QueryParams))
		}
		pathExpr = "path"
	} else if hasQueryParams {
		// When query params exist, we need a mutable path variable
		fmt.Fprintf(&buf, "\tpath := %q\n", fmtStr)
		buf.WriteString(generateQueryStringBlock(op.QueryParams))
		pathExpr = "path"
	} else {
		pathExpr = fmt.Sprintf("%q", fmtStr)
	}

	// The operation id rides ctx, for an executor (ExecutorRequest.OperationID).
	opCtx := fmt.Sprintf("withOperation(ctx, %q)", op.OperationID)
	ctxArg := opCtx
	if op.NoRetry {
		ctxArg = "WithNoRetry(" + opCtx + ")"
	}

	switch op.HTTPMethod {
	case "GET":
		fmt.Fprintf(&buf, "\tresp, err := s.client.Get(%s, %s)\n", ctxArg, pathExpr)
		buf.WriteString("\tif err != nil {\n\t\treturn nil, nil, err\n\t}\n")
		buf.WriteString(generateUnmarshalReturn(op))

	case "POST":
		bodyArg := "nil"
		if op.HasRequestBody {
			bodyArg = "req"
		}
		postCtx := ctxArg
		if op.IdempotentPost {
			postCtx = "WithIdempotent(" + ctxArg + ")"
		}

		if returnsData {
			fmt.Fprintf(&buf, "\tresp, err := s.client.Post(%s, %s, %s)\n", postCtx, pathExpr, bodyArg)
			buf.WriteString("\tif err != nil {\n\t\treturn nil, nil, err\n\t}\n")
			buf.WriteString(generateUnmarshalReturn(op))
		} else {
			fmt.Fprintf(&buf, "\tresp, err := s.client.Post(%s, %s, %s)\n", postCtx, pathExpr, bodyArg)
			buf.WriteString("\treturn resp, err\n")
		}

	case "PATCH":
		bodyArg := "nil"
		if op.HasRequestBody {
			bodyArg = "req"
		}
		if returnsData {
			fmt.Fprintf(&buf, "\tresp, err := s.client.Patch(%s, %s, %s)\n", ctxArg, pathExpr, bodyArg)
			buf.WriteString("\tif err != nil {\n\t\treturn nil, nil, err\n\t}\n")
			buf.WriteString(generateUnmarshalReturn(op))
		} else {
			fmt.Fprintf(&buf, "\tresp, err := s.client.Patch(%s, %s, %s)\n", ctxArg, pathExpr, bodyArg)
			buf.WriteString("\treturn resp, err\n")
		}

	case "PUT":
		bodyArg := "nil"
		if op.HasRequestBody {
			bodyArg = "req"
		}
		fmt.Fprintf(&buf, "\tresp, err := s.client.Put(%s, %s, %s)\n", ctxArg, pathExpr, bodyArg)
		buf.WriteString("\tif err != nil {\n\t\treturn nil, nil, err\n\t}\n")
		buf.WriteString(generateUnmarshalReturn(op))

	case "DELETE":
		fmt.Fprintf(&buf, "\treturn s.client.Delete(%s, %s)\n", ctxArg, pathExpr)
	}

	return buf.String()
}

// ---------------------------------------------------------------------------
// Keyed operations generation
// ---------------------------------------------------------------------------

// generateKeyedOperations emits keyedOperations: every POST operation the
// behavior model does not mark idempotent, the calls that carry an
// Idempotency-Key, each with the retry block its spec declares. The client
// reads the block only while its API origin honours keys (README,
// "Idempotency keys"); until then such a call is sent once, as before.
func generateKeyedOperations(services map[string]*ServiceDef, model BehaviorModel) (string, int, error) {
	var ops []ParsedOp
	for _, svc := range services {
		for _, op := range svc.Operations {
			if op.HTTPMethod == "POST" && !op.IdempotentPost {
				ops = append(ops, op)
			}
		}
	}
	sort.Slice(ops, func(a, b int) bool { return ops[a].OperationID < ops[b].OperationID })

	var buf strings.Builder
	buf.WriteString("// Code generated from openapi.json and behavior-model.json — DO NOT EDIT.\n")
	buf.WriteString("package fizzy\n\n")
	buf.WriteString("import \"time\"\n\n")
	buf.WriteString("// keyedOperations are the POST operations the spec does not mark\n")
	buf.WriteString("// idempotent, each with the retry block it declares. A call of one carries\n")
	buf.WriteString("// an Idempotency-Key, and retries under its block only while the client's\n")
	buf.WriteString("// API origin honours keys (README, \"Idempotency keys\").\n")
	buf.WriteString("//\n")
	buf.WriteString("// To update: run 'go run ./cmd/generate-services/' from the go directory.\n")
	buf.WriteString("var keyedOperations = map[string]RetryPolicy{\n")
	for _, op := range ops {
		entry, ok := model.Operations[op.OperationID]
		if !ok {
			return "", 0, fmt.Errorf("%s has no behavior-model entry", op.OperationID)
		}
		var retryOn []int
		if raw := strings.TrimSpace(string(entry.Retry.RetryOn)); raw != "" && raw != "null" {
			if err := json.Unmarshal(entry.Retry.RetryOn, &retryOn); err != nil {
				return "", 0, fmt.Errorf("%s retry_on: %w", op.OperationID, err)
			}
		}
		if entry.Retry.Max < 1 {
			return "", 0, fmt.Errorf("%s declares max %d; every operation declares at least one attempt", op.OperationID, entry.Retry.Max)
		}
		if entry.Retry.Max == 1 {
			fmt.Fprintf(&buf, "\t%q: {MaxAttempts: 1},\n", op.OperationID)
			continue
		}
		codes := make([]string, len(retryOn))
		for i, c := range retryOn {
			codes[i] = strconv.Itoa(c)
		}
		fmt.Fprintf(&buf, "\t%q: {MaxAttempts: %d, RetryOn: []int{%s}, BaseDelay: %d * time.Millisecond, Backoff: %q},\n",
			op.OperationID, entry.Retry.Max, strings.Join(codes, ", "), entry.Retry.BaseDelayMs, entry.Retry.Backoff)
	}
	buf.WriteString("}\n")
	return buf.String(), len(ops), nil
}

// ---------------------------------------------------------------------------
// Operations registry generation
// ---------------------------------------------------------------------------

func generateOperationsRegistry(services map[string]*ServiceDef) string {
	var buf strings.Builder

	buf.WriteString("// Code generated from openapi.json — DO NOT EDIT.\n")
	buf.WriteString("package fizzy\n\n")
	buf.WriteString("// OperationRegistry maps every OpenAPI operationId to its Go service method.\n")
	buf.WriteString("// The drift check script (scripts/check-service-drift.sh) verifies this\n")
	buf.WriteString("// registry stays in sync with openapi.json.\n")
	buf.WriteString("//\n")
	buf.WriteString("// To update: run 'go run ./cmd/generate-services/' from the go directory.\n")
	buf.WriteString("var OperationRegistry = map[string]string{\n")

	// Sort services for stable output
	serviceNames := make([]string, 0, len(services))
	for name := range services {
		serviceNames = append(serviceNames, name)
	}
	sort.Strings(serviceNames)

	for i, name := range serviceNames {
		svc := services[name]
		if i > 0 {
			buf.WriteString("\n")
		}
		fmt.Fprintf(&buf, "\t// %s\n", name)

		ops := make([]ParsedOp, len(svc.Operations))
		copy(ops, svc.Operations)
		sort.Slice(ops, func(a, b int) bool {
			return ops[a].OperationID < ops[b].OperationID
		})

		for _, op := range ops {
			methodName := deriveMethodName(op.OperationID, name)
			fmt.Fprintf(&buf, "\t%q: %q,\n",
				op.OperationID,
				name+"Service."+methodName)
		}
	}

	buf.WriteString("}\n")
	return buf.String()
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

func main() {
	// Determine paths
	// The generator runs from go/ directory: cd go && go run ./cmd/generate-services/
	// openapi.json and behavior-model.json are in the repo root (one level up)
	openapiPath := filepath.Join("..", "openapi.json")
	behaviorPath := filepath.Join("..", "behavior-model.json")
	outputDir := filepath.Join("pkg", "fizzy")

	data, err := os.ReadFile(openapiPath)
	if err != nil {
		log.Fatalf("reading openapi.json: %v", err)
	}

	var spec OpenAPISpec
	if err := json.Unmarshal(data, &spec); err != nil {
		log.Fatalf("parsing openapi.json: %v", err)
	}

	// Load behavior model to determine which operations disable retry
	behaviorData, err := os.ReadFile(behaviorPath)
	if err != nil {
		log.Fatalf("reading behavior-model.json: %v", err)
	}
	var behaviorModel BehaviorModel
	if err := json.Unmarshal(behaviorData, &behaviorModel); err != nil {
		log.Fatalf("parsing behavior-model.json: %v", err)
	}

	httpMethods := []string{"get", "post", "put", "patch", "delete"}
	services := map[string]*ServiceDef{}

	for path, pathItem := range spec.Paths {
		for _, method := range httpMethods {
			raw, ok := pathItem[method]
			if !ok {
				continue
			}

			var op Operation
			if err := json.Unmarshal(raw, &op); err != nil {
				log.Fatalf("parsing operation at %s %s: %v", method, path, err)
			}

			if op.OperationID == "" {
				continue
			}

			// Parse the operation
			parsed := ParsedOp{
				OperationID: op.OperationID,
				HTTPMethod:  strings.ToUpper(method),
				Path:        path,
			}

			// Path params and query params
			for _, p := range op.Parameters {
				switch p.In {
				case "path":
					parsed.PathParams = append(parsed.PathParams, p.Name)
				case "query":
					parsed.QueryParams = append(parsed.QueryParams, QueryParam{
						Name:       p.Name,
						GoName:     snakeToCamel(p.Name),
						SchemaType: p.Schema.Type,
						Required:   p.Required,
					})
				}
			}

			// Request body
			if op.RequestBody != nil {
				if jsonContent, ok := op.RequestBody.Content["application/json"]; ok {
					if jsonContent.Schema.Ref != "" {
						parsed.HasRequestBody = true
						parts := strings.Split(jsonContent.Schema.Ref, "/")
						parsed.BodyRefName = parts[len(parts)-1]
					}
				}
			}

			// Response data: check 200/201 for content with schema
			parsed.HasResponseData = false
			for _, code := range []string{"200", "201"} {
				if resp, ok := op.Responses[code]; ok {
					if resp.Content != nil {
						if jsonContent, ok := resp.Content["application/json"]; ok {
							if jsonContent.Schema.Ref != "" {
								parsed.HasResponseData = true
								parsed.ResponseRefName = resolveRef(jsonContent.Schema.Ref)
							}
						}
					}
				}
			}

			// Resolve response type from schema
			if parsed.ResponseRefName != "" {
				parsed.ResponseGoType, parsed.ResponseIsList = responseTypeName(
					parsed.ResponseRefName, spec.Components.Schemas)
			}

			// Pagination
			parsed.HasPagination = op.Pagination != nil
			if op.Pagination != nil {
				var trait PaginationTrait
				if err := json.Unmarshal(*op.Pagination, &trait); err != nil {
					log.Fatalf("parsing x-fizzy-pagination of %s: %v", op.OperationID, err)
				}
				parsed.PaginationStyle = trait.Style
			}

			// A second, empty success: only a typed singular result can be
			// absent, so refuse the extension anywhere else rather than drop it.
			if op.NoContentSuccess != nil {
				if err := checkNoContentSuccess(parsed, op.NoContentSuccess); err != nil {
					log.Fatalf("x-fizzy-no-content-success on %s: %v", op.OperationID, err)
				}
				parsed.NoContentWhen = op.NoContentSuccess.When
			}

			// NoRetry: non-POST operations with retry_on: null in behavior model
			if parsed.HTTPMethod != "POST" {
				if entry, ok := behaviorModel.Operations[op.OperationID]; ok {
					if string(entry.Retry.RetryOn) == "null" {
						parsed.NoRetry = true
					}
				}
			}

			// IdempotentPost: POST operations marked idempotent in behavior model
			if parsed.HTTPMethod == "POST" {
				if entry, ok := behaviorModel.Operations[op.OperationID]; ok && entry.Idempotent {
					parsed.IdempotentPost = true
				}
			}

			// Group into service
			svcName := deriveServiceName(op.OperationID)
			if services[svcName] == nil {
				services[svcName] = &ServiceDef{Name: svcName}
			}
			services[svcName].Operations = append(services[svcName].Operations, parsed)
		}
	}

	// Refuse a page sibling whose name collides before writing any file.
	if err := checkPageSiblings(services); err != nil {
		log.Fatalf("page siblings: %v", err)
	}

	// Generate service files
	totalOps := 0
	for name, svc := range services {
		code := generateServiceFile(*svc)

		filename := toSnakeCase(name) + "_service.go"
		outPath := filepath.Join(outputDir, filename)

		if err := writeGoFile(outPath, code); err != nil {
			log.Fatalf("writing %s: %v", outPath, err)
		}
		fmt.Printf("Generated %s (%d operations)\n", filename, len(svc.Operations))
		totalOps += len(svc.Operations)
	}

	// Generate operations registry
	registryCode := generateOperationsRegistry(services)
	registryPath := filepath.Join(outputDir, "operations_registry.go")
	if err := writeGoFile(registryPath, registryCode); err != nil {
		log.Fatalf("writing operations_registry.go: %v", err)
	}
	fmt.Printf("Generated operations_registry.go (%d operations)\n", totalOps)

	// Generate the keyed creates' declared retry blocks
	keyedCode, keyedCount, err := generateKeyedOperations(services, behaviorModel)
	if err != nil {
		log.Fatalf("keyed operations: %v", err)
	}
	keyedPath := filepath.Join(outputDir, "operations_keyed.go")
	if err := writeGoFile(keyedPath, keyedCode); err != nil {
		log.Fatalf("writing operations_keyed.go: %v", err)
	}
	fmt.Printf("Generated operations_keyed.go (%d operations)\n", keyedCount)

	fmt.Printf("\nGenerated %d services with %d operations total.\n", len(services), totalOps)
}

func writeGoFile(path string, code string) error {
	formatted, err := format.Source([]byte(code))
	if err != nil {
		return err
	}
	return os.WriteFile(path, formatted, 0600)
}

// isSimplePlural returns true if the remainder is the service resource
// singular or plural (e.g. "Card" for "Cards", "Comments" for "Comments").
func isSimplePlural(remainder, serviceName string) bool {
	sn := strings.ToLower(serviceName)
	r := strings.ToLower(remainder)
	return r == sn || r+"s" == sn || r == strings.TrimSuffix(sn, "s")
}

// isTopLevelResource returns true if the name matches one of the 15 service
// resource names. Used to avoid doc comments like "creates a card" for
// ReactionsService.CreateCard (which creates a reaction, not a card).
func isTopLevelResource(name string) bool {
	resources := map[string]bool{
		"AccessToken": true, "Account": true, "Board": true, "Card": true,
		"Column": true, "Comment": true, "Device": true, "Identity": true,
		"Notification": true, "Pin": true, "Reaction": true, "Search": true,
		"Session": true, "Step": true, "Tag": true, "Upload": true,
		"User": true, "Webhook": true,
	}
	return resources[name]
}

// indefiniteArticle returns "a" or "an" based on the phonetic start of word.
func indefiniteArticle(word string) string {
	if len(word) == 0 {
		return "a"
	}
	// Words starting with a vowel letter but consonant sound
	lower := strings.ToLower(word)
	if strings.HasPrefix(lower, "uni") || strings.HasPrefix(lower, "use") ||
		strings.HasPrefix(lower, "user") {
		return "a"
	}
	if strings.ContainsRune("aeiou", rune(lower[0])) {
		return "an"
	}
	return "a"
}

// toSnakeCase converts PascalCase to snake_case.
func toSnakeCase(s string) string {
	var result strings.Builder
	for i, r := range s {
		if i > 0 && r >= 'A' && r <= 'Z' {
			result.WriteByte('_')
		}
		result.WriteRune(r)
	}
	return strings.ToLower(result.String())
}

// camelToWords splits a PascalCase or camelCase string into lowercase
// space-separated words. e.g. "AccessToken" -> "access token",
// "Closed" -> "closed", "Settings" -> "settings".
func camelToWords(s string) string {
	var words []string
	start := 0
	for i := 1; i < len(s); i++ {
		if s[i] >= 'A' && s[i] <= 'Z' {
			words = append(words, strings.ToLower(s[start:i]))
			start = i
		}
	}
	words = append(words, strings.ToLower(s[start:]))
	return strings.Join(words, " ")
}

// smartPlural pluralizes a resource name for List doc comments.
// It handles:
//   - Words already ending in "s" (e.g. "settings") -> returned as-is
//   - Adjectives that modify a noun (e.g. "closed" for Card response -> "closed cards")
//   - Multi-word phrases -> pluralize the last word only
//   - Normal nouns -> append "s"
func smartPlural(resource, serviceName string, op ParsedOp) string {
	words := strings.Fields(resource)
	last := words[len(words)-1]

	// If the last word looks like an adjective (ends in "ed") and doesn't
	// match the service resource, qualify it with the response type noun
	// (e.g. ListClosed on BoardsService returns []Card -> "closed cards").
	// Fall back to service resource if no response type is available.
	svcResource := strings.ToLower(serviceName)
	svcSingular := strings.TrimSuffix(svcResource, "s")
	if strings.HasSuffix(last, "ed") && last != svcSingular {
		noun := svcResource
		if op.ResponseGoType != "" {
			typeName := strings.TrimPrefix(op.ResponseGoType, "generated.")
			noun = strings.ToLower(typeName) + "s"
		}
		return resource + " " + noun
	}

	// Already ends in "s" -> return as-is
	if strings.HasSuffix(last, "s") {
		return resource
	}

	// Pluralize the last word
	words[len(words)-1] = last + "s"
	return strings.Join(words, " ")
}

// isUncountable returns true if the resource is an uncountable noun that
// should not be preceded by an article. A resource is uncountable when it
// ends in "s" and matches the singular service resource (e.g. "settings"
// in NotificationsService where the service singular is "notification",
// but the method resource is "settings").
func isUncountable(resource, serviceName string) bool {
	svcSingular := strings.TrimSuffix(strings.ToLower(serviceName), "s")
	return strings.HasSuffix(resource, "s") && resource != svcSingular
}
