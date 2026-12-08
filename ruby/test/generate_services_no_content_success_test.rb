# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "tmpdir"

load File.expand_path("../scripts/generate-services.rb", __dir__)

# The service generator's x-fizzy-no-content-success: an operation carrying it
# returns nil on a 204 and decodes every other status, with the extension's
# "when" in its doc comment; one without it is emitted exactly as before; and
# a malformed extension, or one on an operation with no single result, stops
# generation.
class GenerateServicesNoContentSuccessTest < Minitest::Test
  WHEN = "the update removes the caller's own access to the widget"

  def test_an_operation_with_the_extension_returns_nil_on_a_204
    code = generate(widget_path(update_op("x-fizzy-no-content-success" => { "when" => WHEN })))

    assert_includes code, 'response = http_patch("/#{path_param(account_id)}/widgets/#{path_param(widget_id)}", body: compact_params(name: name), ' \
                          "operation: operation, request_options: request_options)\n" \
                          "          response.status == 204 ? nil : response.json\n"
    assert_includes code, "# Returns no widget (nil) when #{WHEN}: Fizzy answers that with a 204 and no body."
    assert_includes code, "# @return [Hash, nil] response data, or nil on that 204"
    refute_includes code, "request_options).json"
    RubyVM::InstructionSequence.compile(code)
  end

  def test_an_operation_without_the_extension_is_unchanged
    code = generate(widget_path(update_op))

    assert_includes code, 'http_patch("/#{path_param(account_id)}/widgets/#{path_param(widget_id)}", body: compact_params(name: name), ' \
                          "operation: operation, request_options: request_options).json\n"
    assert_includes code, "# @return [Hash] response data"
    refute_includes code, "response.status"
    refute_includes code, "Returns no"
  end

  def test_names_the_result_when_the_schema_has_no_resource_ref
    op = update_op("x-fizzy-no-content-success" => { "when" => WHEN })
    op["responses"]["200"]["content"]["application/json"]["schema"] = { "type" => "object" }

    assert_includes generate(widget_path(op)), "# Returns no result (nil) when #{WHEN}"
  end

  def test_refuses_an_extension_without_a_condition
    [ {}, { "when" => "" }, { "when" => "  " }, "yes" ].each do |ext|
      error = assert_raises(ArgumentError) { generate(widget_path(update_op("x-fizzy-no-content-success" => ext))) }
      assert_match(/UpdateWidget: x-fizzy-no-content-success needs a non-empty "when"/, error.message)
    end
  end

  def test_refuses_the_extension_on_a_void_or_list_operation
    void = update_op("x-fizzy-no-content-success" => { "when" => WHEN })
    void["responses"] = { "204" => { "description" => "no content" } }
    list = update_op("x-fizzy-no-content-success" => { "when" => WHEN })
    list["responses"]["200"]["content"]["application/json"]["schema"] = { "type" => "array" }
    list_ref = update_op("x-fizzy-no-content-success" => { "when" => WHEN })
    list_ref["responses"]["200"]["content"]["application/json"]["schema"] = { "$ref" => "#/components/schemas/ListWidgetsResponseContent" }

    [ void, list, list_ref ].each do |op|
      error = assert_raises(ArgumentError) { generate(widget_path(op)) }
      assert_match(/UpdateWidget: x-fizzy-no-content-success needs a single JSON result/, error.message)
    end
  end

  private

  def update_op(extra = {})
    {
      "operationId" => "UpdateWidget",
      "tags" => [ "Boards" ],
      "parameters" => [
        { "name" => "accountId", "in" => "path", "required" => true, "schema" => { "type" => "string" } },
        { "name" => "widgetId", "in" => "path", "required" => true, "schema" => { "type" => "string" } }
      ],
      "requestBody" => { "content" => { "application/json" => { "schema" => { "$ref" => "#/components/schemas/UpdateWidgetRequestContent" } } } },
      "responses" => {
        "200" => { "content" => { "application/json" => { "schema" => { "$ref" => "#/components/schemas/UpdateWidgetResponseContent" } } } }
      }
    }.merge(extra)
  end

  def widget_path(op)
    { "/{accountId}/widgets/{widgetId}" => { "patch" => op } }
  end

  def generate(paths)
    schemas = {
      "Widget" => { "type" => "object", "properties" => { "name" => { "type" => "string" } } },
      "UpdateWidgetRequestContent" => { "type" => "object", "properties" => { "name" => { "type" => "string" } } },
      "UpdateWidgetResponseContent" => { "$ref" => "#/components/schemas/Widget" },
      "ListWidgetsResponseContent" => { "type" => "array", "items" => { "$ref" => "#/components/schemas/Widget" } }
    }
    Dir.mktmpdir("fizzy-gen-test") do |dir|
      openapi = File.join(dir, "openapi.json")
      File.write(openapi, JSON.generate("openapi" => "3.0.0", "paths" => paths, "components" => { "schemas" => schemas }))
      out = File.join(dir, "services")
      capture_io { ServiceGenerator.new(openapi).generate(out) }
      Dir.glob(File.join(out, "*.rb")).sum("") { |f| File.read(f) }
    end
  end
end
