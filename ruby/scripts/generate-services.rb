#!/usr/bin/env ruby
# frozen_string_literal: true

# Generates Ruby service classes from OpenAPI spec.
#
# Usage: ruby scripts/generate-services.rb [--openapi ../openapi.json] [--output lib/fizzy/generated/services]
#
# This generator:
# 1. Parses openapi.json
# 2. Groups operations by tag
# 3. Maps operationIds to method names
# 4. Generates Ruby service files

require 'json'
require 'fileutils'
require_relative 'wire_formats'

# Service generator for Ruby SDK
class ServiceGenerator
  METHODS = %w[get post put patch delete].freeze

  # Schema reference cache for resolving $ref
  attr_reader :schemas

  # Tag to service name mapping for Fizzy's 15 services
  TAG_TO_SERVICE = {
    'Identity' => 'Identity',
    'Boards' => 'Boards',
    'Columns' => 'Columns',
    'Cards' => 'Cards',
    'Comments' => 'Comments',
    'Steps' => 'Steps',
    'Reactions' => 'Reactions',
    'Notifications' => 'Notifications',
    'Tags' => 'Tags',
    'Users' => 'Users',
    'Pins' => 'Pins',
    'Uploads' => 'Uploads',
    'Webhooks' => 'Webhooks',
    'Sessions' => 'Sessions',
    'Devices' => 'Devices',
    'Untagged' => 'Miscellaneous'
  }.freeze

  # Method name overrides for Fizzy operations
  METHOD_NAME_OVERRIDES = {
    'GetMyIdentity' => 'me',
    'UpdateMyTimezone' => 'update_timezone',
    'ListCardReactions' => 'list_for_card',
    'CreateCardReaction' => 'create_for_card',
    'DeleteCardReaction' => 'delete_for_card',
    'ListCommentReactions' => 'list_for_comment',
    'CreateCommentReaction' => 'create_for_comment',
    'DeleteCommentReaction' => 'delete_for_comment',
    'ReadNotification' => 'read',
    'UnreadNotification' => 'unread',
    'BulkReadNotifications' => 'bulk_read',
    'GetNotificationTray' => 'tray',
    'CreateDirectUpload' => 'create_direct',
    'ActivateWebhook' => 'activate',
    'CreateSession' => 'create',
    'RedeemMagicLink' => 'redeem_magic_link',
    'DestroySession' => 'destroy',
    'CompleteJoin' => 'complete_join',
    'CompleteSignup' => 'complete_signup',
    'RegisterDevice' => 'register',
    'UnregisterDevice' => 'unregister',
    'CloseCard' => 'close',
    'ReopenCard' => 'reopen',
    'PostponeCard' => 'postpone',
    'TriageCard' => 'triage',
    'UnTriageCard' => 'untriage',
    'GoldCard' => 'gold',
    'UngoldCard' => 'ungold',
    'AssignCard' => 'assign',
    'SelfAssignCard' => 'self_assign',
    'TagCard' => 'tag',
    'WatchCard' => 'watch',
    'UnwatchCard' => 'unwatch',
    'PinCard' => 'pin',
    'UnpinCard' => 'unpin',
    'MoveCard' => 'move',
    'DeleteCardImage' => 'delete_image',
    'DeactivateUser' => 'deactivate'
  }.freeze

  # Verb patterns for extracting method names
  VERB_PATTERNS = [
    { prefix: 'List', method: 'list' },
    { prefix: 'Get', method: 'get' },
    { prefix: 'Create', method: 'create' },
    { prefix: 'Update', method: 'update' },
    { prefix: 'Delete', method: 'delete' },
    { prefix: 'Close', method: 'close' },
    { prefix: 'Reopen', method: 'reopen' },
    { prefix: 'Postpone', method: 'postpone' },
    { prefix: 'Triage', method: 'triage' },
    { prefix: 'Assign', method: 'assign' },
    { prefix: 'Watch', method: 'watch' },
    { prefix: 'Unwatch', method: 'unwatch' },
    { prefix: 'Pin', method: 'pin' },
    { prefix: 'Unpin', method: 'unpin' },
    { prefix: 'Move', method: 'move' },
    { prefix: 'Tag', method: 'tag' },
    { prefix: 'Read', method: 'read' },
    { prefix: 'Unread', method: 'unread' },
    { prefix: 'Activate', method: 'activate' },
    { prefix: 'Deactivate', method: 'deactivate' },
    { prefix: 'Register', method: 'register' },
    { prefix: 'Unregister', method: 'unregister' },
    { prefix: 'Redeem', method: 'redeem' },
    { prefix: 'Destroy', method: 'destroy' },
    { prefix: 'Complete', method: 'complete' },
    { prefix: 'Self', method: 'self' },
    { prefix: 'Gold', method: 'gold' },
    { prefix: 'Ungold', method: 'ungold' },
    { prefix: 'Bulk', method: 'bulk' }
  ].freeze

  SIMPLE_RESOURCES = %w[
    board boards column columns card cards comment comments step steps
    reaction reactions notification notifications tag tags user users
    pin pins upload uploads webhook webhooks session sessions device devices
    identity cardimage directupload magiclink signup
  ].freeze

  def initialize(openapi_path, behavior_model_path: nil)
    # Open enums read back as one enum, whichever form openapi.json writes them
    # in (WireFormats.collapse_open_enums); a malformed wrapper raises.
    doc = JSON.parse(File.read(openapi_path))
    # A date or date-or-instant anywhere in the document has no Ruby mapping
    # yet; refuse it before anything is written.
    WireFormats.refuse_unmapped_wire_formats(doc)
    @openapi = WireFormats.collapse_open_enums(doc)
    @schemas = @openapi.dig('components', 'schemas') || {}
    behavior_model_path ||= File.join(File.dirname(openapi_path), 'behavior-model.json')
    @behavior_model = File.exist?(behavior_model_path) ? JSON.parse(File.read(behavior_model_path)) : {}
  end

  # keyed_output: where to write the keyed-operations table
  # ({#generate_keyed_operations}); nil writes none.
  def generate(output_dir, keyed_output: nil)
    FileUtils.mkdir_p(output_dir)

    services = group_operations
    generated_files = []

    services.each do |name, service|
      code = generate_service(service)
      filename = "#{to_snake_case(name)}_service.rb"
      filepath = File.join(output_dir, filename)
      File.write(filepath, code)
      generated_files << filename
      puts "Generated #{filename} (#{service[:operations].length} operations)"
    end

    if keyed_output
      File.write(keyed_output, generate_keyed_operations)
      puts "Generated #{File.basename(keyed_output)} (#{keyed_operations.length} keyed operations)"
    end

    puts "\nGenerated #{services.length} services with " \
         "#{services.values.sum { |s| s[:operations].length }} operations total."
    generated_files
  end

  # The POST operations the behavior model does not mark idempotent, by
  # operationId in byte order, each with the retry block it declares
  # (README, "Idempotency keys"). An operation the model does not describe,
  # or whose block names no attempt count, declares one attempt.
  # @return [Hash{String => Hash}]
  def keyed_operations
    @keyed_operations ||= @openapi['paths'].each_value.filter_map do |path_item|
      operation = path_item['post']
      behavior = operation && @behavior_model.dig('operations', operation['operationId'])
      if operation && operation['operationId'] && !behavior&.dig('idempotent')
        block = behavior&.dig('retry') || {}
        [ operation['operationId'], {
          max_attempts: [ block['max'].to_i, 1 ].max,
          retry_on: Array(block['retry_on']),
          base_delay_ms: block['base_delay_ms'],
          backoff: block['backoff']
        } ]
      end
    end.sort_by(&:first).to_h
  end

  # The Ruby source of Fizzy::KeyedOperations: {#keyed_operations} as a
  # frozen table the HTTP layer reads to know which POSTs carry an
  # Idempotency-Key and the block they retry under once the origin honours
  # keys.
  # @return [String]
  def generate_keyed_operations
    rows = keyed_operations.map do |id, block|
      fields = block.map { |name, value| "#{name}: #{value.inspect}" }.join(', ')
      "      #{id.inspect} => { #{fields} }.freeze"
    end
    <<~RUBY
      # frozen_string_literal: true

      module Fizzy
        # The POST operations the spec does not mark idempotent, each with the
        # retry block it declares. A call of one carries an Idempotency-Key, and
        # retries under its block only while the client's API origin honours
        # keys (README, "Idempotency keys").
        #
        # @generated from OpenAPI spec and behavior-model.json
        module KeyedOperations
          BLOCKS = {
      #{rows.join(",\n")}
          }.freeze
        end
      end
    RUBY
  end

  private

  def group_operations
    services = {}

    @openapi['paths'].each do |path, path_item|
      METHODS.each do |method|
        operation = path_item[method]
        next unless operation

        tag = operation['tags']&.first
        parsed = parse_operation(path, method, operation)
        next if parsed.nil?

        service_name = if tag && TAG_TO_SERVICE.key?(tag)
          TAG_TO_SERVICE[tag]
        else
          derive_service_name(operation['operationId'])
        end

        services[service_name] ||= {
          name: service_name,
          class_name: "#{service_name}Service",
          description: "Service for #{service_name} operations",
          operations: []
        }

        services[service_name][:operations] << parsed
      end
    end

    services
  end

  # Derive service name from operationId when tags are absent.
  OPERATION_SERVICE_OVERRIDES = {
    'GetMyIdentity' => 'Identity',
    'UpdateMyTimezone' => 'Identity',
    'CreateDirectUpload' => 'Uploads',
    'RedeemMagicLink' => 'Sessions',
    'CompleteJoin' => 'Sessions',
    'CompleteSignup' => 'Sessions',
    'GetNotificationTray' => 'Notifications',
    'BulkReadNotifications' => 'Notifications',
    'DeleteCardImage' => 'Cards',
    'ListBoardAccesses' => 'Boards',
    'ListActivities' => 'Cards',
    'RequestEmailAddressChange' => 'Users',
    'ConfirmEmailAddressChange' => 'Users',
    'CreateUserDataExport' => 'Users',
    'GetUserDataExport' => 'Users',
    'ListWebhookDeliveries' => 'Webhooks'
  }.freeze

  SERVICE_SUFFIXES = [
    [ 'CommentReactions', 'Reactions' ],
    [ 'CommentReaction', 'Reactions' ],
    [ 'CardReactions', 'Reactions' ],
    [ 'CardReaction', 'Reactions' ],
    [ 'Notifications', 'Notifications' ],
    [ 'Notification', 'Notifications' ],
    [ 'Comments', 'Comments' ],
    [ 'Comment', 'Comments' ],
    [ 'Webhooks', 'Webhooks' ],
    [ 'Webhook', 'Webhooks' ],
    [ 'Columns', 'Columns' ],
    [ 'Column', 'Columns' ],
    [ 'Boards', 'Boards' ],
    [ 'Board', 'Boards' ],
    [ 'Cards', 'Cards' ],
    [ 'Card', 'Cards' ],
    [ 'Steps', 'Steps' ],
    [ 'Step', 'Steps' ],
    [ 'Users', 'Users' ],
    [ 'User', 'Users' ],
    [ 'Tags', 'Tags' ],
    [ 'Pins', 'Pins' ],
    [ 'Session', 'Sessions' ],
    [ 'Device', 'Devices' ]
  ].freeze

  def derive_service_name(operation_id)
    return OPERATION_SERVICE_OVERRIDES[operation_id] if OPERATION_SERVICE_OVERRIDES.key?(operation_id)

    SERVICE_SUFFIXES.each do |suffix, service|
      return service if operation_id.end_with?(suffix)
    end

    'Miscellaneous'
  end

  def parse_operation(path, method, operation)
    operation_id = operation['operationId']
    return nil if operation_id.nil?
    method_name = extract_method_name(operation_id)
    http_method = method.upcase
    description = operation['description']&.lines&.first&.strip || "#{method_name} operation"

    # Extract path parameters
    path_params = (operation['parameters'] || [])
                  .select { |p| p['in'] == 'path' }
                  .map { |p| { name: p['name'], type: schema_to_ruby_type(p['schema']), description: doc_line(p['description']) } }

    # Extract query parameters
    query_params = (operation['parameters'] || [])
                   .select { |p| p['in'] == 'query' }
                   .map do |p|
      {
        name: p['name'],
        type: schema_to_ruby_type(p['schema']),
        required: p['required'] || false,
        description: doc_line(p['description'])
      }
    end

    # Check for request body (JSON or binary)
    body_schema_ref = operation.dig('requestBody', 'content', 'application/json', 'schema')
    has_binary_body = operation.dig('requestBody', 'content', 'application/octet-stream', 'schema')

    # Extract body parameters from schema
    body_params = extract_body_params(body_schema_ref)

    # Check response
    success_response = operation.dig('responses', '200') || operation.dig('responses', '201')
    response_schema = success_response&.dig('content', 'application/json', 'schema')
    returns_void = response_schema.nil?
    returns_array = response_schema&.dig('type') == 'array'
    no_content_when = no_content_success(operation, returns_void: returns_void,
                                         paginated: returns_array || !!operation['x-fizzy-pagination'] ||
                                                    resolved_type(response_schema) == 'array')

    # Check behavior model for retry overrides
    no_retry = false
    idempotent_post = false
    behavior = @behavior_model.dig('operations', operation_id)
    if behavior
      if behavior.dig('retry', 'retry_on').nil? && http_method != 'POST'
        no_retry = true
      end
      # POST operations marked idempotent in the behavior model should be retried
      if http_method == 'POST' && behavior['idempotent']
        idempotent_post = true
      end
    end

    {
      operation_id: operation_id,
      method_name: method_name,
      http_method: http_method,
      path: convert_path(path),
      description: description,
      path_params: path_params,
      query_params: query_params,
      body_params: body_params,
      has_body: body_params.any?,
      has_binary_body: !!has_binary_body,
      returns_void: returns_void,
      returns_array: returns_array,
      is_mutation: http_method != 'GET',
      has_pagination: !!operation['x-fizzy-pagination'],
      no_retry: no_retry,
      idempotent_post: idempotent_post,
      no_content_when: no_content_when,
      result_noun: no_content_when && result_noun(response_schema)
    }
  end

  # x-fizzy-no-content-success: the operation also succeeds with a 204 and no
  # body, under the condition its +when+ names. Returns that condition as one
  # doc line, or nil when the operation carries no such extension. A malformed
  # extension, or one on an operation with no single result to make optional
  # (void, or a list), stops generation rather than emitting a method that
  # decodes the empty body.
  def no_content_success(operation, returns_void:, paginated:)
    ext = operation['x-fizzy-no-content-success']
    condition = ext.is_a?(Hash) ? doc_line(ext['when']) : nil
    operation_id = operation['operationId']

    if ext.nil?
      nil
    elsif condition.nil? || condition.empty?
      raise ArgumentError, "#{operation_id}: x-fizzy-no-content-success needs a non-empty \"when\""
    elsif returns_void || paginated
      raise ArgumentError, "#{operation_id}: x-fizzy-no-content-success needs a single JSON result to make optional"
    else
      condition
    end
  end

  # A response schema's type once its $ref chain is followed, so a list behind a
  # *ResponseContent alias reads as the array it is.
  def resolved_type(schema)
    seen = 0
    while schema && schema['$ref'] && seen < 8
      schema = resolve_schema_ref(schema)
      seen += 1
    end
    schema&.dig('type')
  end

  # The result's name for the 204 doc line: the resource a *ResponseContent
  # schema refers to (UpdateBoardResponseContent -> Board -> "board"), else
  # "result".
  def result_noun(response_schema)
    content = response_schema && resolve_schema_ref(response_schema)
    ref = content&.dig('$ref') || response_schema&.dig('$ref')
    name = ref&.split('/')&.last
    name = nil if name&.end_with?('ResponseContent')
    name ? to_snake_case(name).tr('_', ' ') : 'result'
  end

  # Extract body parameters from a schema reference
  def extract_body_params(schema_ref)
    return [] unless schema_ref

    # Resolve $ref
    schema = resolve_schema_ref(schema_ref)
    return [] unless schema && schema['properties']

    required_fields = schema['required'] || []

    schema['properties'].map do |name, prop|
      type = schema_to_ruby_type(prop)
      format_hint = extract_format_hint(prop)
      {
        name: name,
        type: type,
        required: required_fields.include?(name),
        description: doc_line(prop['description']),
        format_hint: format_hint
      }
    end
  end

  # Resolve a schema reference to its definition
  def resolve_schema_ref(schema_or_ref)
    return schema_or_ref unless schema_or_ref['$ref']

    ref_path = schema_or_ref['$ref']
    if ref_path.start_with?('#/components/schemas/')
      schema_name = ref_path.split('/').last
      @schemas[schema_name]
    end
  end

  # Extract format hint for documentation
  def extract_format_hint(prop)
    return nil unless prop

    case prop['format']
    when 'date'
      'YYYY-MM-DD'
    when 'date-time'
      'RFC3339 (e.g., 2024-12-15T09:00:00Z)'
    end
  end

  def extract_method_name(operation_id)
    return METHOD_NAME_OVERRIDES[operation_id] if METHOD_NAME_OVERRIDES.key?(operation_id)

    VERB_PATTERNS.each do |pattern|
      if operation_id.start_with?(pattern[:prefix])
        remainder = operation_id[pattern[:prefix].length..]
        return pattern[:method] if remainder.empty?

        resource = to_snake_case(remainder)
        return pattern[:method] if simple_resource?(resource)

        return "#{pattern[:method]}_#{resource}"
      end
    end

    to_snake_case(operation_id)
  end

  def simple_resource?(resource)
    SIMPLE_RESOURCES.include?(resource.downcase.gsub('_', ''))
  end

  def convert_path(path)
    # Convert {camelCaseParam} to #{path_param(snake_case_param)}: each argument
    # escaped as exactly one path segment, and refused when it cannot be one.
    path.gsub(/\{(\w+)\}/) do |_match|
      param = ::Regexp.last_match(1)
      snake_param = to_snake_case(param)
      "\#{path_param(#{snake_param})}"
    end
  end

  def schema_to_ruby_type(schema)
    return 'Object' unless schema
    return 'Hash' if schema['$ref']

    case schema['type']
    when 'object' then 'Hash'
    when 'integer' then 'Integer'
    when 'boolean' then 'Boolean'
    when 'array' then 'Array'
    else 'String'
    end
  end

  # A spec description as one comment line: the spec wraps long ones, and a
  # raw newline in a YARD @param would end the comment and leave the rest of
  # the sentence as code.
  def doc_line(text)
    text&.split&.join(' ')
  end

  def to_snake_case(str)
    str.gsub(/\[\]\z/, '')
       .gsub(/([a-z\d])([A-Z])/, '\1_\2')
       .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
       .downcase
  end

  def generate_service(service)
    lines = []

    # Check if any operation uses URI encoding (binary uploads with query params)
    needs_uri = service[:operations].any? { |op| op[:has_binary_body] && op[:query_params].any? }

    lines << '# frozen_string_literal: true'
    lines << ''
    lines << 'require "uri"' if needs_uri
    lines << '' if needs_uri
    lines << 'module Fizzy'
    lines << '  module Services'
    lines << "    # #{service[:description]}"
    lines << '    #'
    lines << '    # @generated from OpenAPI spec'
    lines << "    class #{service[:class_name]} < BaseService"

    check_page_sibling_names!(service)

    service[:operations].each do |op|
      lines << ''
      lines.concat(generate_method(op, service_name: service[:name]))
      next unless page_sibling?(op)

      lines << ''
      lines.concat(generate_page_method(op, service_name: service[:name]))
    end

    lines << '    end'
    lines << '  end'
    lines << 'end'
    lines << ''

    lines.join("\n")
  end

  def generate_method(op, service_name:)
    lines = []

    # Method signature
    params = build_params(op)

    # YARD documentation
    lines << "      # #{op[:description]}"

    # Add @param tags for path params
    op[:path_params].each do |p|
      ruby_name = to_snake_case(p[:name])
      type = p[:type] || 'Integer'
      desc = p[:description] || "#{ruby_name.gsub('_', ' ')} ID"
      lines << "      # @param #{ruby_name} [#{type}] #{desc}"
    end

    # Add @param tags for binary upload params
    if op[:has_binary_body]
      lines << '      # @param data [String] Binary file data to upload'
      lines << '      # @param content_type [String] MIME type of the file'
    end

    # Add @param tags for body params
    if op[:body_params]&.any?
      op[:body_params].each do |b|
        ruby_name = to_snake_case(b[:name])
        type = b[:type] || 'Object'
        type = "#{type}, nil" unless b[:required]
        desc = b[:description] || ruby_name.gsub('_', ' ')
        format_hint = b[:format_hint] ? " (#{b[:format_hint]})" : ''
        lines << "      # @param #{ruby_name} [#{type}] #{desc}#{format_hint}"
      end
    end

    # Add @param tags for query params
    op[:query_params].each do |q|
      ruby_name = to_snake_case(q[:name])
      type = q[:type] || 'String'
      type = "#{type}, nil" unless q[:required]
      desc = q[:description] || ruby_name.gsub('_', ' ')
      lines << "      # @param #{ruby_name} [#{type}] #{desc}"
    end

    lines << '      # @param request_options [Fizzy::RequestOptions, nil] per-call options carried to the transport'

    # Add @return tag
    if op[:no_content_when]
      lines << '      #'
      lines << "      # Returns no #{op[:result_noun]} (nil) when #{op[:no_content_when]}: Fizzy answers that with a 204 and no body."
      lines << "      # @return [Hash, nil] response data, or nil on that 204"
    elsif op[:returns_void]
      lines << '      # @return [void]'
    elsif op[:returns_array] || op[:has_pagination]
      lines << '      # @return [Enumerator<Hash>] paginated results'
    else
      lines << '      # @return [Hash] response data'
    end

    lines << "      def #{op[:method_name]}(#{params})"

    # Build the path
    path_expr = build_path_expression(op)

    is_paginated = op[:returns_array] || op[:has_pagination]
    hook_kwargs = build_hook_kwargs(op, service_name)

    if is_paginated
      # wrap_paginated defers hooks to actual iteration time (lazy-safe)
      lines << "        wrap_paginated(#{hook_kwargs}) do |operation|"
      body_lines = generate_list_method_body(op, path_expr)
      body_lines.each { |l| lines << "  #{l}" }
      lines << '        end'
    else
      lines << "        with_operation(#{hook_kwargs}) do |operation|"

      body_lines = if op[:returns_void]
        generate_void_method_body(op, path_expr)
      elsif op[:no_content_when]
        optional_result_body(generate_get_method_body(op, path_expr))
      else
        generate_get_method_body(op, path_expr)
      end

      body_lines.each { |l| lines << "  #{l}" }
      lines << '        end'
    end

    lines << '      end'
    lines
  end

  # The page sibling's name: the walking method's name with `_page` appended
  # (README, "Single-page reads").
  def page_method_name(op)
    "#{op[:method_name]}_page"
  end

  # Only operations the spec marks paginated (x-fizzy-pagination) get a page
  # sibling. A bare-array operation without the trait (ListWebhooks) still
  # walks, but has no sibling.
  def page_sibling?(op)
    op[:has_pagination]
  end

  # Refuses a service whose page sibling name would collide with any other
  # method on it -- a generated operation (whichever order the two are emitted
  # in) or another sibling. Emitting both would leave the later `def` silently
  # replacing the earlier one, so generation stops instead.
  def check_page_sibling_names!(service)
    taken = service[:operations].to_h { |op| [ op[:method_name], op[:operation_id] ] }

    service[:operations].select { |op| page_sibling?(op) }.each do |op|
      sibling = page_method_name(op)
      if taken.key?(sibling)
        raise ArgumentError, "#{op[:operation_id]}: page sibling #{sibling.inspect} collides with " \
                             "#{taken[sibling]} on #{service[:class_name]}"
      end

      taken[sibling] = "the page sibling of #{op[:operation_id]}"
    end
  end

  # The single-page sibling of a link-paginated operation: the walking
  # method's parameters plus a continuation. It is eager (one request when
  # called), so it reports the walking operation through with_operation.
  def generate_page_method(op, service_name:)
    lines = []
    lines << "      # #{op[:description]}"
    lines << '      #'
    lines << '      # Reads ONE page with exactly one request (README, "Single-page reads"). Pass'
    lines << "      # the returned page's #next back as continuation: to read the page after it."
    lines << '      # With a continuation the request is a GET to it verbatim and the query'
    lines << '      # parameters are ignored, since the continuation carries the query of the read'
    lines << '      # it continues; a continuation whose path is not the one these path parameters'
    lines << '      # build is refused with Fizzy::UsageError before any request.'
    op[:path_params].each do |p|
      ruby_name = to_snake_case(p[:name])
      lines << "      # @param #{ruby_name} [#{p[:type] || 'Integer'}] #{p[:description] || "#{ruby_name.gsub('_', ' ')} ID"}"
    end
    op[:query_params].each do |q|
      ruby_name = to_snake_case(q[:name])
      desc = q[:description] || ruby_name.gsub('_', ' ')
      desc = "#{desc} (required without a continuation; ignored with one)" if q[:required]
      lines << "      # @param #{ruby_name} [#{q[:type] || 'String'}, nil] #{desc}"
    end
    lines << "      # @param continuation [String, nil] a previous page's #next from this method; nil or empty"
    lines << '      #   reads the first page. It must be an absolute URL on the configured base URL\'s origin,'
    lines << '      #   on the path these path parameters build, or Fizzy::UsageError is raised before any request.'
    lines << '      # @param request_options [Fizzy::RequestOptions, nil] per-call options for the one request'
    lines << "      # @return [Fizzy::Page] this page's items and the continuation for the next one"

    # continuation before request_options, which stays last as on every method
    params = [ build_page_params(op), 'continuation: nil', 'request_options: nil' ].reject(&:empty?).join(', ')
    lines << "      def #{page_method_name(op)}(#{params})"
    lines << "        with_operation(#{build_hook_kwargs(op, service_name)}) do |operation|"

    required_query = op[:query_params].select { |q| q[:required] }
    if required_query.any?
      names = required_query.map { |q| "#{to_snake_case(q[:name])}: #{to_snake_case(q[:name])}" }
      lines << "          require_first_page_params!(continuation, #{names.join(', ')})"
    end

    path_expr = build_path_expression(op)
    if op[:query_params].any?
      param_names = op[:query_params].map { |q| "#{to_snake_case(q[:name])}: #{to_snake_case(q[:name])}" }
      lines << "          params = compact_params(#{param_names.join(', ')})"
      lines << "          read_page(#{path_expr}, params: params, continuation: continuation, operation: operation, request_options: request_options)"
    else
      lines << "          read_page(#{path_expr}, continuation: continuation, operation: operation, request_options: request_options)"
    end

    lines << '        end'
    lines << '      end'
    lines
  end

  # A page sibling's parameters: the walk's path parameters, still required
  # (step 2c needs them), and every query parameter optional, the walk's
  # required ones included: they are needed only for the first page, and the
  # sibling checks that at call time (README, "Single-page reads").
  def build_page_params(op)
    params = op[:path_params].map { |p| "#{to_snake_case(p[:name])}:" }
    required_query_params = op[:query_params].select { |q| q[:required] }
    optional_query_params = op[:query_params].reject { |q| q[:required] }
    (required_query_params + optional_query_params).each do |q|
      params << "#{to_snake_case(q[:name])}: nil"
    end
    params.join(', ')
  end

  def build_hook_kwargs(op, service_name)
    kwargs = []
    kwargs << "service: \"#{service_name.downcase}\""
    kwargs << "operation: \"#{op[:operation_id]}\""
    kwargs << "is_mutation: #{op[:is_mutation]}"

    resource_param = op[:path_params].last
    kwargs << "resource_id: #{to_snake_case(resource_param[:name])}" if resource_param

    kwargs.join(', ')
  end

  def build_params(op)
    params = []

    # Path parameters as keyword args
    op[:path_params].each do |p|
      params << "#{to_snake_case(p[:name])}:"
    end

    # Binary upload parameters
    if op[:has_binary_body]
      params << 'data:'
      params << 'content_type:'
    elsif op[:has_body]
      # Required body params first (no default), then optional (with nil default)
      required_body_params = op[:body_params].select { |b| b[:required] }
      optional_body_params = op[:body_params].reject { |b| b[:required] }

      required_body_params.each do |b|
        params << "#{to_snake_case(b[:name])}:"
      end

      optional_body_params.each do |b|
        params << "#{to_snake_case(b[:name])}: nil"
      end
    end

    # Query parameters - required first, then optional
    required_query_params = op[:query_params].select { |q| q[:required] }
    optional_query_params = op[:query_params].reject { |q| q[:required] }

    required_query_params.each do |q|
      params << "#{to_snake_case(q[:name])}:"
    end

    optional_query_params.each do |q|
      params << "#{to_snake_case(q[:name])}: nil"
    end

    # Every generated operation takes per-call request options, last.
    params << 'request_options: nil'

    params.join(', ')
  end

  # Build body hash expression from explicit body params
  def build_body_expression(op)
    return '{}' unless op[:body_params]&.any?

    param_mappings = op[:body_params].map do |b|
      ruby_name = to_snake_case(b[:name])
      "#{b[:name]}: #{ruby_name}"
    end

    "compact_params(#{param_mappings.join(', ')})"
  end

  def build_path_expression(op)
    "\"#{op[:path]}\""
  end

  def retryable_kwarg_for(op)
    if op[:no_retry]
      ', retryable: false'
    elsif op[:idempotent_post]
      ', retryable: true'
    else
      ''
    end
  end

  def generate_void_method_body(op, path_expr)
    lines = []
    http_method = op[:http_method].downcase
    retryable_kwarg = retryable_kwarg_for(op)

    if op[:has_body]
      body_expr = build_body_expression(op)
      lines << "        http_#{http_method}(#{path_expr}, body: #{body_expr}#{retryable_kwarg}, operation: operation, request_options: request_options)"
    else
      lines << "        http_#{http_method}(#{path_expr}#{retryable_kwarg}, operation: operation, request_options: request_options)"
    end
    lines << '        nil'
    lines
  end

  # A result the operation may answer with a 204 and no body: the request's
  # response is kept, and only a 204 reads as nil. Every other status decodes,
  # so a 200 with an empty body is still a decode error.
  def optional_result_body(request_lines)
    request = request_lines.join("\n")
    unless request_lines.length == 1 && request.end_with?('.json')
      raise ArgumentError, "x-fizzy-no-content-success: unexpected request shape #{request.inspect}"
    end

    [ request.delete_suffix('.json').sub(/\A(\s*)/, '\1response = '), '        response.status == 204 ? nil : response.json' ]
  end

  def generate_list_method_body(op, path_expr)
    lines = []

    if op[:query_params].any?
      param_names = op[:query_params].map { |q| "#{to_snake_case(q[:name])}: #{to_snake_case(q[:name])}" }
      lines << "        params = compact_params(#{param_names.join(', ')})"
      lines << "        paginate(#{path_expr}, params: params, operation: operation, request_options: request_options)"
    else
      lines << "        paginate(#{path_expr}, operation: operation, request_options: request_options)"
    end

    lines
  end

  def generate_get_method_body(op, path_expr)
    lines = []
    http_method = op[:http_method].downcase
    retryable_kwarg = retryable_kwarg_for(op)

    if op[:has_binary_body]
      if op[:query_params].any?
        query_parts = op[:query_params].map do |q|
          "#{q[:name]}=\#{URI.encode_www_form_component(#{to_snake_case(q[:name])}.to_s)}"
        end
        query_string = query_parts.join('&')
        path_expr_with_query = path_expr.sub(/"$/, "?#{query_string}\"")
        lines << "        http_#{http_method}_raw(#{path_expr_with_query}, body: data, content_type: content_type, " \
                 'operation: operation, request_options: request_options).json'
      else
        lines << "        http_#{http_method}_raw(#{path_expr}, body: data, content_type: content_type, " \
                 'operation: operation, request_options: request_options).json'
      end
    elsif op[:has_body]
      body_expr = build_body_expression(op)
      lines << "        http_#{http_method}(#{path_expr}, body: #{body_expr}#{retryable_kwarg}, operation: operation, request_options: request_options).json"
    elsif op[:query_params].any?
      param_names = op[:query_params].map { |q| "#{to_snake_case(q[:name])}: #{to_snake_case(q[:name])}" }
      lines << "        http_#{http_method}(#{path_expr}, params: compact_params(#{param_names.join(', ')})#{retryable_kwarg}, " \
               'operation: operation, request_options: request_options).json'
    else
      lines << "        http_#{http_method}(#{path_expr}#{retryable_kwarg}, operation: operation, request_options: request_options).json"
    end

    lines
  end
end

# Main execution
if __FILE__ == $PROGRAM_NAME
  openapi_path = nil
  output_dir = nil

  i = 0
  while i < ARGV.length
    case ARGV[i]
    when '--openapi'
      openapi_path = ARGV[i + 1]
      i += 2
    when '--output'
      output_dir = ARGV[i + 1]
      i += 2
    else
      i += 1
    end
  end

  openapi_path ||= File.expand_path('../../openapi.json', __dir__)
  output_dir ||= File.expand_path('../lib/fizzy/generated/services', __dir__)

  unless File.exist?(openapi_path)
    warn "Error: OpenAPI file not found: #{openapi_path}"
    exit 1
  end

  generator = ServiceGenerator.new(openapi_path)
  generator.generate(output_dir, keyed_output: File.join(File.dirname(output_dir), 'keyed_operations.rb'))
end
