package main

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestResolveRef(t *testing.T) {
	got := resolveRef("#/components/schemas/Board")
	if got != "Board" {
		t.Errorf("resolveRef = %q, want %q", got, "Board")
	}
}

func TestResponseTypeName_Singular(t *testing.T) {
	schemas := map[string]json.RawMessage{
		"GetBoardResponseContent": json.RawMessage(`{"$ref": "#/components/schemas/Board"}`),
	}
	goType, isList := responseTypeName("GetBoardResponseContent", schemas)
	if goType != "generated.Board" || isList {
		t.Errorf("got (%q, %v), want (\"generated.Board\", false)", goType, isList)
	}
}

func TestResponseTypeName_List(t *testing.T) {
	schemas := map[string]json.RawMessage{
		"ListBoardsResponseContent": json.RawMessage(`{"type": "array", "items": {"$ref": "#/components/schemas/Board"}}`),
	}
	goType, isList := responseTypeName("ListBoardsResponseContent", schemas)
	if goType != "generated.Board" || !isList {
		t.Errorf("got (%q, %v), want (\"generated.Board\", true)", goType, isList)
	}
}

func TestResponseTypeName_Missing(t *testing.T) {
	schemas := map[string]json.RawMessage{}
	goType, isList := responseTypeName("NoSuchSchema", schemas)
	if goType != "" || isList {
		t.Errorf("got (%q, %v), want (\"\", false)", goType, isList)
	}
}

func TestGenerateMethod_TypedSingularReturn(t *testing.T) {
	op := ParsedOp{
		OperationID:     "GetBoard",
		HTTPMethod:      "GET",
		Path:            "/{accountId}/boards/{boardId}",
		PathParams:      []string{"accountId", "boardId"},
		HasResponseData: true,
		ResponseRefName: "GetBoardResponseContent",
		ResponseGoType:  "generated.Board",
		ResponseIsList:  false,
	}
	code := generateMethod("Boards", op)
	if !strings.Contains(code, "*generated.Board, *Response, error") {
		t.Errorf("expected typed return in signature, got:\n%s", code)
	}
	if !strings.Contains(code, "resp.UnmarshalData(&result)") {
		t.Errorf("expected UnmarshalData call, got:\n%s", code)
	}
	if !strings.Contains(code, "return &result, resp, nil") {
		t.Errorf("expected pointer return, got:\n%s", code)
	}
}

// Every generated call names its operation on ctx (for an executor's
// ExecutorRequest.OperationID), inside the retry markers.
func TestGenerateMethod_NamesTheOperationOnCtx(t *testing.T) {
	for _, tc := range []struct {
		op   ParsedOp
		want string
	}{
		{ParsedOp{OperationID: "GetBoard", HTTPMethod: "GET", Path: "/{accountId}/boards/{boardId}", PathParams: []string{"accountId", "boardId"}},
			`s.client.Get(withOperation(ctx, "GetBoard"), `},
		{ParsedOp{OperationID: "ListBoards", HTTPMethod: "GET", Path: "/{accountId}/boards.json", PathParams: []string{"accountId"}, HasResponseData: true, HasPagination: true, ResponseGoType: "generated.Board", ResponseIsList: true},
			`s.client.Get(withOperation(ctx, "ListBoards"), path)`},
		{ParsedOp{OperationID: "UnpinCard", HTTPMethod: "DELETE", Path: "/{accountId}/cards/{cardNumber}/pin.json", PathParams: []string{"accountId", "cardNumber"}, NoRetry: true},
			`s.client.Delete(WithNoRetry(withOperation(ctx, "UnpinCard")), `},
		{ParsedOp{OperationID: "PublishBoard", HTTPMethod: "POST", Path: "/{accountId}/boards/{boardId}/publication.json", PathParams: []string{"accountId", "boardId"}, IdempotentPost: true},
			`s.client.Post(WithIdempotent(withOperation(ctx, "PublishBoard")), `},
		{ParsedOp{OperationID: "CreateBoard", HTTPMethod: "POST", Path: "/{accountId}/boards.json", PathParams: []string{"accountId"}, HasRequestBody: true, BodyRefName: "CreateBoardRequestContent"},
			`s.client.Post(withOperation(ctx, "CreateBoard"), `},
	} {
		if code := generateMethod("Boards", tc.op); !strings.Contains(code, tc.want) {
			t.Errorf("%s: want %q in:\n%s", tc.op.OperationID, tc.want, code)
		}
	}
}

func TestGenerateMethod_TypedListReturn(t *testing.T) {
	op := ParsedOp{
		OperationID:     "ListBoards",
		HTTPMethod:      "GET",
		Path:            "/{accountId}/boards.json",
		PathParams:      []string{"accountId"},
		HasResponseData: true,
		HasPagination:   true,
		ResponseRefName: "ListBoardsResponseContent",
		ResponseGoType:  "generated.Board",
		ResponseIsList:  true,
	}
	code := generateMethod("Boards", op)
	if !strings.Contains(code, "[]generated.Board, *Response, error") {
		t.Errorf("expected slice return in signature, got:\n%s", code)
	}
	if !strings.Contains(code, "var result []generated.Board") {
		t.Errorf("expected slice declaration, got:\n%s", code)
	}
}

func TestGenerateMethod_QueryParams(t *testing.T) {
	op := ParsedOp{
		OperationID:     "GetNotificationTray",
		HTTPMethod:      "GET",
		Path:            "/{accountId}/notifications/tray.json",
		PathParams:      []string{"accountId"},
		HasResponseData: true,
		ResponseRefName: "GetNotificationTrayResponseContent",
		ResponseGoType:  "generated.NotificationTray",
		QueryParams: []QueryParam{
			{Name: "include_read", GoName: "includeRead", SchemaType: "boolean"},
		},
	}
	code := generateMethod("Notifications", op)
	if !strings.Contains(code, "includeRead *bool") {
		t.Errorf("expected *bool parameter, got:\n%s", code)
	}
	if !strings.Contains(code, "include_read=%t") {
		t.Errorf("expected query string formatting, got:\n%s", code)
	}
}

func TestGenerateDocComment_ServiceQualifiedResources(t *testing.T) {
	tests := []struct {
		name       string
		methodName string
		service    string
		op         ParsedOp
		want       string
	}{
		{
			name:       "list board accesses",
			methodName: "ListBoardAccesses",
			service:    "Boards",
			want:       "// ListBoardAccesses returns board accesses.\n",
		},
		{
			name:       "list webhook deliveries",
			methodName: "ListWebhookDeliveries",
			service:    "Webhooks",
			want:       "// ListWebhookDeliveries returns webhook deliveries.\n",
		},
		{
			name:       "create user data export",
			methodName: "CreateUserDataExport",
			service:    "Users",
			want:       "// CreateUserDataExport creates a user data export.\n",
		},
		{
			name:       "get user data export",
			methodName: "GetUserDataExport",
			service:    "Users",
			want:       "// GetUserDataExport returns a user data export.\n",
		},
		{
			name:       "keep top-level resource wording",
			methodName: "CreateDirectUpload",
			service:    "Uploads",
			want:       "// CreateDirectUpload creates an upload.\n",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := generateDocComment(tt.methodName, tt.service, tt.op)
			if got != tt.want {
				t.Fatalf("generateDocComment(%q, %q) = %q, want %q", tt.methodName, tt.service, got, tt.want)
			}
		})
	}
}

func TestSnakeToCamel(t *testing.T) {
	tests := []struct {
		in, want string
	}{
		{"include_read", "includeRead"},
		{"board_id", "boardId"},
		{"q", "q"},
		{"some_long_name", "someLongName"},
	}
	for _, tt := range tests {
		got := snakeToCamel(tt.in)
		if got != tt.want {
			t.Errorf("snakeToCamel(%q) = %q, want %q", tt.in, got, tt.want)
		}
	}
}

func linkListOp(opID, path string) ParsedOp {
	return ParsedOp{
		OperationID:     opID,
		HTTPMethod:      "GET",
		Path:            path,
		HasResponseData: true,
		HasPagination:   true,
		PaginationStyle: "link",
		ResponseGoType:  "generated.Board",
		ResponseIsList:  true,
	}
}

func TestGeneratePageSibling_EmitsSibling(t *testing.T) {
	svc := ServiceDef{Name: "Cards", Operations: []ParsedOp{
		linkListOp("ListColumnCards", "/{accountId}/boards/{boardId}/columns/{columnId}/cards.json"),
	}}
	code := generateServiceFile(svc)
	for _, want := range []string{
		"func (s *CardsService) ListColumnCardsPage(ctx context.Context, boardID string, columnID string, path string, continuation string) (*Page[generated.Board], error) {",
		"An empty continuation means the first page",
		"built from this call's account and boardID, columnID and path (query aside)",
		"a continuation whose path is not the one these arguments build",
		"continuation or not",
		"\tif err := checkPagePath(path); err != nil {\n\t\treturn nil, err\n\t}\n\treturn readPage(",
		"return readPage(withOperation(ctx, \"ListColumnCards\"), s.client.parent, continuation, func(ctx context.Context) ([]generated.Board, *Response, error) {",
		"return s.ListColumnCards(ctx, boardID, columnID, path)",
	} {
		if !strings.Contains(code, want) {
			t.Errorf("missing %q in:\n%s", want, code)
		}
	}
}

func TestGeneratePageSibling_NonListName(t *testing.T) {
	op := linkListOp("SearchCards", "/{accountId}/search.json")
	op.QueryParams = []QueryParam{{Name: "q", GoName: "q", SchemaType: "string"}}
	code := generatePageSibling("Search", op)
	if !strings.Contains(code, "func (s *SearchService) SearchPage(ctx context.Context, q *string, continuation string) (*Page[generated.Board], error) {") {
		t.Errorf("unexpected sibling:\n%s", code)
	}
	if strings.Contains(code, "checkPagePath") {
		t.Errorf("a sibling without a path argument must not check one:\n%s", code)
	}
	if strings.Contains(code, "ErrUsage") {
		t.Errorf("an optional query parameter must not be checked:\n%s", code)
	}
}

// A required query parameter of the walk stays a pointer in the sibling's
// signature and is checked only when there is no continuation, for any
// parameter name and alongside optional ones.
func TestGeneratePageSibling_RequiredQueryParamsNeededOnlyWithoutContinuation(t *testing.T) {
	op := linkListOp("FindWidgets", "/{accountId}/widgets/{shelfId}/find.json")
	op.QueryParams = []QueryParam{
		{Name: "term", GoName: "term", SchemaType: "string", Required: true},
		{Name: "limit", GoName: "limit", SchemaType: "integer"},
		{Name: "exact", GoName: "exact", SchemaType: "boolean", Required: true},
	}
	code := generatePageSibling("Widgets", op)
	for _, want := range []string{
		"func (s *WidgetsService) FindWidgetsPage(ctx context.Context, shelfID string, term *string, limit *int64, exact *bool, continuation string) (*Page[generated.Board], error) {",
		"\tif continuation == \"\" && term == nil {\n\t\treturn nil, ErrUsage(\"FindWidgetsPage: term is required without a continuation\")\n\t}\n",
		"\tif continuation == \"\" && exact == nil {\n\t\treturn nil, ErrUsage(\"FindWidgetsPage: exact is required without a continuation\")\n\t}\n",
		"// term and exact are required only without a continuation",
		"with a continuation they are ignored",
		"built from this call's account and shelfID (query aside)",
	} {
		if !strings.Contains(code, want) {
			t.Errorf("missing %q in:\n%s", want, code)
		}
	}
	if strings.Contains(code, "limit == nil") {
		t.Errorf("an optional query parameter must not be checked:\n%s", code)
	}
	// The checks come before readPage, so a missing one sends nothing.
	if strings.Index(code, "exact == nil") > strings.Index(code, "return readPage(") {
		t.Errorf("required-parameter checks must precede readPage:\n%s", code)
	}
	// The walk's own signature is unchanged and checks nothing.
	walk := generateServiceFile(ServiceDef{Name: "Widgets", Operations: []ParsedOp{op}})
	if !strings.Contains(walk, "func (s *WidgetsService) FindWidgets(ctx context.Context, shelfID string, term *string, limit *int64, exact *bool) ([]generated.Board, *Response, error) {") {
		t.Errorf("walk signature changed:\n%s", walk)
	}
	if strings.Count(walk, "is required without a continuation") != 2 {
		t.Errorf("only the sibling checks required parameters:\n%s", walk)
	}
}

func TestGeneratePageSibling_NoSiblingWithoutLinkPagination(t *testing.T) {
	plain := linkListOp("ListWebhooks", "/{accountId}/boards/{boardId}/webhooks.json")
	plain.HasPagination = false
	plain.PaginationStyle = ""
	other := linkListOp("ListBoards", "/{accountId}/boards.json")
	other.PaginationStyle = "offset"
	code := generateServiceFile(ServiceDef{Name: "Boards", Operations: []ParsedOp{plain, other}})
	if strings.Contains(code, "Page(") {
		t.Errorf("expected no page sibling, got:\n%s", code)
	}
}

func TestCheckPageSiblings_RefusesCollisions(t *testing.T) {
	list := linkListOp("ListBoards", "/{accountId}/boards.json")
	// ListPageBoards derives the method name ListPage, which is also List's
	// sibling name. The refusal must not depend on which is emitted first.
	clash := ParsedOp{OperationID: "ListPageBoards", HTTPMethod: "GET", Path: "/{accountId}/boards/page.json"}
	for name, ops := range map[string][]ParsedOp{
		"method after list":  {list, clash},
		"method before list": {clash, list},
	} {
		t.Run(name, func(t *testing.T) {
			err := checkPageSiblings(map[string]*ServiceDef{"Boards": {Name: "Boards", Operations: ops}})
			if err == nil || !strings.Contains(err.Error(), "ListPage") {
				t.Fatalf("expected a ListPage collision, got %v", err)
			}
		})
	}

	t.Run("two siblings with one name", func(t *testing.T) {
		a := linkListOp("ListBoards", "/{accountId}/boards.json")
		b := linkListOp("ListBoard", "/{accountId}/board.json")
		err := checkPageSiblings(map[string]*ServiceDef{"Boards": {Name: "Boards", Operations: []ParsedOp{a, b}}})
		if err == nil || !strings.Contains(err.Error(), "page sibling of") {
			t.Fatalf("expected a sibling-sibling collision, got %v", err)
		}
	})

	t.Run("no collision", func(t *testing.T) {
		err := checkPageSiblings(map[string]*ServiceDef{"Boards": {Name: "Boards", Operations: []ParsedOp{list}}})
		if err != nil {
			t.Fatalf("unexpected refusal: %v", err)
		}
	})
}

func updateBoardOp(when string) ParsedOp {
	return ParsedOp{
		OperationID:     "UpdateBoard",
		HTTPMethod:      "PATCH",
		Path:            "/{accountId}/boards/{boardId}",
		PathParams:      []string{"accountId", "boardId"},
		HasRequestBody:  true,
		BodyRefName:     "UpdateBoardRequestContent",
		HasResponseData: true,
		ResponseRefName: "UpdateBoardResponseContent",
		ResponseGoType:  "generated.Board",
		NoContentWhen:   when,
	}
}

// x-fizzy-no-content-success: a 204 returns a nil result and no error, ahead
// of the decode, and the doc comment says when.
func TestGenerateMethod_NoContentSuccessReturnsNilOn204(t *testing.T) {
	code := generateMethod("Boards", updateBoardOp("the update removes the caller's own access to the board"))
	for _, want := range []string{
		"// Returns no board (nil) when the update removes the caller's own access to the board.\n",
		"func (s *BoardsService) Update(ctx context.Context, boardID string, req *generated.UpdateBoardRequest) (*generated.Board, *Response, error) {",
		"\tif resp.StatusCode == http.StatusNoContent {\n\t\treturn nil, resp, nil\n\t}\n\tvar result generated.Board\n",
	} {
		if !strings.Contains(code, want) {
			t.Errorf("missing %q in:\n%s", want, code)
		}
	}
	file := generateServiceFile(ServiceDef{Name: "Boards", Operations: []ParsedOp{updateBoardOp("x")}})
	if !strings.Contains(file, "\t\"net/http\"\n") {
		t.Errorf("service file with a no-content operation must import net/http:\n%s", file)
	}
}

// Without the extension the method is unchanged: no 204 branch, no extra
// doc line, no net/http import.
func TestGenerateMethod_NoNoContentBranchWithoutTheExtension(t *testing.T) {
	code := generateMethod("Boards", updateBoardOp(""))
	if strings.Contains(code, "StatusNoContent") || strings.Contains(code, "Returns no") {
		t.Errorf("unflagged operation got a no-content branch:\n%s", code)
	}
	file := generateServiceFile(ServiceDef{Name: "Boards", Operations: []ParsedOp{updateBoardOp("")}})
	if strings.Contains(file, "net/http") {
		t.Errorf("unflagged service file imports net/http:\n%s", file)
	}
}

func TestCheckNoContentSuccess_RefusesWhatCannotBeAbsent(t *testing.T) {
	ok := updateBoardOp("")
	if err := checkNoContentSuccess(ok, &NoContentSuccessTrait{When: "w"}); err != nil {
		t.Fatalf("typed singular PATCH refused: %v", err)
	}
	list := ok
	list.ResponseIsList = true
	untyped := ok
	untyped.ResponseGoType = ""
	del := ok
	del.HTTPMethod = "DELETE"
	paged := ok
	paged.HasPagination = true
	for name, c := range map[string]struct {
		op   ParsedOp
		when string
	}{
		"empty when": {ok, " "},
		"list":       {list, "w"},
		"untyped":    {untyped, "w"},
		"delete":     {del, "w"},
		"paginated":  {paged, "w"},
	} {
		if err := checkNoContentSuccess(c.op, &NoContentSuccessTrait{When: c.when}); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}
