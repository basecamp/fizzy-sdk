#!/usr/bin/env ruby
# frozen_string_literal: true

# Proves scripts/check-resource-routes.rb rejects each kind of breakage it is
# for, and accepts the committed table. Run by `make resource-routes-check`.

require "json"
require "yaml"
require_relative "check-resource-routes"

ROOT = File.expand_path("..", __dir__)

def base
  {
    openapi: JSON.parse(File.read(File.join(ROOT, "openapi.json"))),
    table: JSON.parse(File.read(File.join(ROOT, "spec", "resource-routes.json"))),
    evidence: YAML.safe_load(File.read(File.join(ROOT, "spec", "resource-route-evidence.yml"))),
    pin: JSON.parse(File.read(File.join(ROOT, "spec", "api-provenance.json"))).dig("fizzy", "revision")
  }
end

def kind(input, name)
  input[:table]["kinds"].find { |k| k["kind"] == name }
end

def op(input, id)
  input[:openapi]["paths"].each_value { |item| item.each_value { |o| return o if o.is_a?(Hash) && o["operationId"] == id } }
end

failures = []
clean = ResourceRouteCheck.errors(**base)
failures << "the committed table fails: #{clean.join('; ')}" unless clean.empty?

cases = {
  "a trait on a write" => [ "must be a GET", ->(i) {
    write = i[:openapi]["paths"]["/{accountId}/cards/{cardNumber}"].find { |m, o| m != "get" && o.is_a?(Hash) }.last
    write["x-fizzy-resource-route"] = { "kind" => "CardWrite" }
    i[:table]["kinds"] << { "kind" => "CardWrite", "operation" => write["operationId"],
                            "labels" => kind(i, "Card")["labels"], "paths" => [ "cards/{cardNumber}/x" ] }
    i[:evidence]["paths"]["cards/{cardNumber}/x"] = { "draw" => "d", "controller" => "c" }
  } ],
  "a table that drops a traited operation" => [ "are not the traited ones", ->(i) { i[:table]["kinds"].reject! { |k| k["kind"] == "Step" } } ],
  "two kinds with one name" => [ "kinds are not unique", ->(i) { kind(i, "Step")["kind"] = "Comment" } ],
  "a path missing a label" => [ "not the operation's", ->(i) { kind(i, "Comment")["paths"] << "comments/{commentId}" } ],
  "labels out of the operation's order" => [ "in order", ->(i) { kind(i, "Column")["paths"] << "columns/{columnId}/boards/{boardId}" } ],
  "a label that is neither type" => [ "neither an id nor a bounded integer", ->(i) { kind(i, "Board")["labels"][0]["type"] = "string" } ],
  "an integer past 2^53 - 1" => [ "neither an id nor a bounded integer", ->(i) { kind(i, "Card")["labels"][0]["max"] = 2**60 } ],
  "a required query input" => [ "required inputs beyond the path labels", ->(i) { op(i, "GetBoard")["parameters"] << { "name" => "q", "in" => "query", "required" => true } } ],
  "two paths that match one URL" => [ "paths can match one URL", ->(i) {
    kind(i, "User")["labels"] = [ { "name" => "boardId", "type" => "id" } ]
    kind(i, "User")["paths"] = [ "boards/{boardId}" ]
  } ],
  "one path listed twice" => [ "paths can match one URL", ->(i) { kind(i, "Webhook")["paths"] << "boards/{boardId}/webhooks/{webhookId}" } ],
  "a required query input named like a label" => [ "required inputs beyond the path labels", ->(i) { op(i, "GetCard")["parameters"] << { "name" => "cardNumber", "in" => "query", "required" => true } } ],
  "a literal the resolver refuses" => [ "nor a literal of", ->(i) {
    kind(i, "Card")["paths"] << "cards/archive/%2F/{cardNumber}"
    i[:evidence]["paths"]["cards/archive/%2F/{cardNumber}"] = { "draw" => "d", "controller" => "c" }
  } ],
  "a path with a trailing slash" => [ "nor a literal of", ->(i) {
    kind(i, "Card")["paths"] << "cards/archive/{cardNumber}/"
    i[:evidence]["paths"]["cards/archive/{cardNumber}/"] = { "draw" => "d", "controller" => "c" }
  } ],
  "a path with no evidence" => [ "has no evidence", ->(i) { i[:evidence]["paths"].delete("cards/{cardNumber}") } ],
  "evidence for a path the table lacks" => [ "which the table does not have", ->(i) { i[:evidence]["paths"]["cards/{cardNumber}/x"] = { "draw" => "d", "controller" => "c" } } ],
  "evidence without a draw" => [ "needs a draw and a controller", ->(i) { i[:evidence]["paths"]["cards/{cardNumber}"].delete("draw") } ],
  "evidence at another revision" => [ "not the provenance pin", ->(i) { i[:evidence]["revision"] = "0" * 40 } ]
}

cases.each do |name, (expected, mutate)|
  input = base
  mutate.call(input)
  errs = ResourceRouteCheck.errors(**input)
  if errs.empty?
    failures << "the check accepted #{name}"
  elsif errs.none? { |e| e.include?(expected) }
    failures << "the check rejected #{name} for another reason: #{errs.join('; ')}"
  end
end

# A literal matches a label only when the label's grammar admits it.
id = { "boardId" => { "type" => "id" } }
int = { "cardNumber" => { "type" => "integer", "max" => (2**31) - 1 } }
{
  [ "boards/#{'a' * 25}", {}, "boards/{boardId}", id ] => true,
  [ "boards/new", {}, "boards/{boardId}", id ] => false,
  [ "boards/#{'a' * 24}", {}, "boards/{boardId}", id ] => false,
  [ "cards/7", {}, "cards/{cardNumber}", int ] => true,
  [ "cards/2147483648", {}, "cards/{cardNumber}", int ] => false,
  [ "cards/07", {}, "cards/{cardNumber}", int ] => false,
  [ "boards/{boardId}", id, "cards/{cardNumber}", int ] => false
}.each do |(a, al, b, bl), want|
  got = ResourceRouteCheck.overlap?(a, al, b, bl)
  failures << "overlap?(#{a}, #{b}) is #{got}, want #{want}" unless got == want
end

if failures.empty?
  puts "check-resource-routes rejects all #{cases.size} kinds of breakage"
else
  failures.each { |f| warn "FAIL: #{f}" }
  exit 1
end
