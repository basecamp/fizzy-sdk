# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "tmpdir"

load File.expand_path("../scripts/generate-services.rb", __dir__)

# The service generator's page siblings: emitted for x-fizzy-pagination
# operations only, and refused (generation raises) on a name collision in
# either emit order.
class GenerateServicesPageSiblingTest < Minitest::Test
  def test_emits_a_sibling_for_a_link_paginated_operation_only
    code = generate(
      "/{accountId}/widgets.json" => { "get" => list_op("ListWidgets", paginated: true) },
      "/{accountId}/gadgets.json" => { "get" => list_op("ListGadgets", paginated: false) }
    )

    assert_includes code, "def list_widgets_page(account_id:, continuation: nil, request_options: nil)"
    assert_includes code, 'with_operation(service: "boards", operation: "ListWidgets", is_mutation: false, ' \
                          "resource_id: account_id) do"
    assert_includes code, 'read_page("/#{path_param(account_id)}/widgets.json", continuation: continuation, operation: operation, ' \
                          "request_options: request_options)"
    assert_includes code, "def list_gadgets(account_id:, request_options: nil)"
    refute_includes code, "list_gadgets_page"
    RubyVM::InstructionSequence.compile(code)
  end

  def test_sibling_keeps_filters_and_drops_nothing_else
    op = list_op("ListWidgets", paginated: true)
    op["parameters"] << { "name" => "tag_ids[]", "in" => "query", "schema" => { "type" => "array" } }
    code = generate("/{accountId}/widgets.json" => { "get" => op })

    assert_includes code, "def list_widgets_page(account_id:, tag_ids: nil, continuation: nil, request_options: nil)"
    assert_includes code, "params = compact_params(tag_ids: tag_ids)"
    assert_includes code, 'read_page("/#{path_param(account_id)}/widgets.json", params: params, continuation: continuation, operation: operation, ' \
                          "request_options: request_options)"
  end

  def test_sibling_makes_required_query_params_optional_and_checks_them_without_a_continuation
    op = list_op("SearchWidgets", paginated: true)
    op["parameters"] << { "name" => "q", "in" => "query", "required" => true, "schema" => { "type" => "string" } }
    op["parameters"] << { "name" => "tag_ids[]", "in" => "query", "schema" => { "type" => "array" } }
    code = generate("/{accountId}/widgets.json" => { "get" => op })

    assert_includes code, "def search_widgets(account_id:, q:, tag_ids: nil, request_options: nil)"
    assert_includes code, "def search_widgets_page(account_id:, q: nil, tag_ids: nil, continuation: nil, request_options: nil)"
    assert_includes code, "require_first_page_params!(continuation, q: q)"
    assert_includes code, "# @param q [String, nil] q (required without a continuation; ignored with one)"
    assert_equal 1, code.scan("require_first_page_params!").length
    RubyVM::InstructionSequence.compile(code)
  end

  def test_sibling_without_required_query_params_checks_nothing
    op = list_op("ListWidgets", paginated: true)
    op["parameters"] << { "name" => "tag_ids[]", "in" => "query", "schema" => { "type" => "array" } }

    refute_includes generate("/{accountId}/widgets.json" => { "get" => op }), "require_first_page_params!"
  end

  def test_refuses_a_sibling_colliding_with_a_later_operation
    assert_collision_refused(
      "/{accountId}/widgets.json" => { "get" => list_op("ListWidgets", paginated: true) },
      "/{accountId}/widgets_page.json" => { "get" => list_op("ListWidgetsPage", paginated: false) }
    )
  end

  def test_refuses_a_sibling_colliding_with_an_earlier_operation
    assert_collision_refused(
      "/{accountId}/widgets_page.json" => { "get" => list_op("ListWidgetsPage", paginated: false) },
      "/{accountId}/widgets.json" => { "get" => list_op("ListWidgets", paginated: true) }
    )
  end

  private

  def list_op(operation_id, paginated:)
    op = {
      "operationId" => operation_id,
      "tags" => [ "Boards" ],
      "parameters" => [ { "name" => "accountId", "in" => "path", "required" => true, "schema" => { "type" => "string" } } ],
      "responses" => { "200" => { "content" => { "application/json" => { "schema" => { "type" => "array" } } } } }
    }
    op["x-fizzy-pagination"] = { "style" => "link", "pageParam" => "page" } if paginated
    op
  end

  def generate(paths)
    Dir.mktmpdir("fizzy-gen-test") do |dir|
      openapi = File.join(dir, "openapi.json")
      File.write(openapi, JSON.generate("openapi" => "3.0.0", "paths" => paths))
      out = File.join(dir, "services")
      capture_io { ServiceGenerator.new(openapi).generate(out) }
      Dir.glob(File.join(out, "*.rb")).sum("") { |f| File.read(f) }
    end
  end

  def assert_collision_refused(paths)
    error = assert_raises(ArgumentError) { generate(paths) }
    assert_match(/page sibling "list_widgets_page" collides with ListWidgetsPage/, error.message)
  end
end
