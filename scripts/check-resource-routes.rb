#!/usr/bin/env ruby
# frozen_string_literal: true

# Holds the URL resolver's route table to its invariants (spec/url-resolution.md
# "Model"). Run by `make resource-routes-check`, part of `make check`.
#
# - every output of scripts/generate-resource-routes matches regeneration;
# - every x-fizzy-resource-route sits on a GET with no request body whose only
#   required inputs are its path labels; kinds and operations are unique;
# - every path's labels are exactly the operation's labels, in its order, and
#   every label is an integer or a Fizzy id;
# - no two paths, of one kind or two, can match one URL path;
# - every path has evidence in spec/resource-route-evidence.yml, at the
#   revision spec/api-provenance.json pins, and nothing else does.
#
# scripts/test-check-resource-routes.rb proves each check rejects what it is for.

require "json"
require "yaml"

module ResourceRouteCheck
  ID = /\A[0-9a-z]{25}\z/
  INT = /\A[1-9][0-9]{0,18}\z/

  module_function

  def labels_of(path)
    path.scan(/\{(\w+)\}/).flatten
  end

  def operations(openapi)
    ops = {}
    openapi.fetch("paths").each do |raw_path, item|
      item.each do |method, op|
        next unless op.is_a?(Hash) && op["operationId"]

        ops[op["operationId"]] = { "path" => raw_path, "method" => method, "op" => op,
                                   "params" => (item["parameters"] || []) + (op["parameters"] || []) }
      end
    end
    ops
  end

  # Whether a literal segment can be a value of a label.
  def literal_fits?(literal, label)
    label["type"] == "id" ? literal.match?(ID) : (literal.match?(INT) && literal.to_i <= label["max"])
  end

  # Whether two table paths can match one URL path.
  def overlap?(a, a_labels, b, b_labels)
    as = a.split("/")
    bs = b.split("/")
    return false unless as.size == bs.size

    as.zip(bs).all? do |x, y|
      xl = x[/\A\{(\w+)\}\z/, 1]
      yl = y[/\A\{(\w+)\}\z/, 1]
      if xl && yl
        a_labels[xl]["type"] == b_labels[yl]["type"]
      elsif xl
        literal_fits?(y, a_labels[xl])
      elsif yl
        literal_fits?(x, b_labels[yl])
      else
        x == y
      end
    end
  end

  def errors(openapi:, table:, evidence:, pin:)
    errs = []
    ops = operations(openapi)
    routed = ops.select { |_, o| o["op"]["x-fizzy-resource-route"] }

    kinds = table.fetch("kinds")
    if routed.keys.sort != kinds.map { |k| k["operation"] }.sort
      errs << "the table's operations #{kinds.map { |k| k['operation'] }.sort} are not the traited ones #{routed.keys.sort}"
    end
    dup = kinds.group_by { |k| k["kind"] }.select { |_, v| v.size > 1 }.keys
    errs << "kinds are not unique: #{dup.join(', ')}" unless dup.empty?
    dup_ops = kinds.group_by { |k| k["operation"] }.select { |_, v| v.size > 1 }.keys
    errs << "an operation carries two kinds: #{dup_ops.join(', ')}" unless dup_ops.empty?

    kinds.each do |k|
      name = "#{k['kind']} (#{k['operation']})"
      o = ops[k["operation"]]
      unless o
        errs << "#{name}: no such operation"
        next
      end
      errs << "#{name}: a resource route must be a GET, not #{o['method'].upcase}" unless o["method"] == "get"
      errs << "#{name}: a resource route's read takes no request body" if o["op"]["requestBody"]
      op_labels = labels_of(o["path"]) - [ "accountId" ]
      extra = o["params"].select { |p| p["required"] && p["in"] != "path" }.map { |p| "#{p['name']} (#{p['in']})" }
      errs << "#{name}: required inputs beyond the path labels: #{extra.join(', ')}" unless extra.empty?
      if k["labels"].map { |l| l["name"] } != op_labels
        errs << "#{name}: table labels #{k['labels'].map { |l| l['name'] }} are not the operation's #{op_labels}"
      end
      k["labels"].each do |l|
        ok = l["type"] == "id" || (l["type"] == "integer" && l["max"].is_a?(Integer) && l["max"].positive? && l["max"] <= (2**53) - 1)
        errs << "#{name}: label #{l['name']} is neither an id nor a bounded integer" unless ok
      end
      k["paths"].each do |path|
        if labels_of(path) != op_labels
          errs << "#{name}: path #{path} has labels #{labels_of(path)}, not the operation's #{op_labels} in order"
        end
        path.split("/", -1).each do |seg|
          next if seg.match?(/\A\{\w+\}\z/)

          unless seg.match?(/\A[a-z0-9_-]+\z/)
            errs << "#{name}: path #{path} has a segment that is neither a whole label nor a literal of [a-z0-9_-]: #{seg}"
          end
        end
      end
    end

    all = kinds.flat_map { |k| k["paths"].map { |p| [ k, p ] } }
    all.combination(2).each do |(ka, pa), (kb, pb)|
      la = ka["labels"].to_h { |l| [ l["name"], l ] }
      lb = kb["labels"].to_h { |l| [ l["name"], l ] }
      errs << "paths can match one URL: #{ka['kind']} #{pa} and #{kb['kind']} #{pb}" if overlap?(pa, la, pb, lb)
    end

    errs << "spec/resource-route-evidence.yml is at #{evidence['revision']}, not the provenance pin #{pin}" unless evidence["revision"] == pin
    listed = (evidence["paths"] || {}).keys
    table_paths = all.map(&:last)
    (table_paths - listed).each { |p| errs << "path #{p} has no evidence in spec/resource-route-evidence.yml" }
    (listed - table_paths).each { |p| errs << "spec/resource-route-evidence.yml lists #{p}, which the table does not have" }
    (evidence["paths"] || {}).each do |p, e|
      errs << "evidence for #{p} needs a draw and a controller" unless e.is_a?(Hash) && e["draw"].is_a?(String) && e["controller"].is_a?(String)
    end
    errs
  end
end

if $PROGRAM_NAME == __FILE__
  root = File.expand_path("..", __dir__)
  fresh = system(File.join(root, "scripts", "generate-resource-routes"), "--check")
  errs = ResourceRouteCheck.errors(
    openapi: JSON.parse(File.read(File.join(root, "openapi.json"))),
    table: JSON.parse(File.read(File.join(root, "spec", "resource-routes.json"))),
    evidence: YAML.safe_load(File.read(File.join(root, "spec", "resource-route-evidence.yml"))),
    pin: JSON.parse(File.read(File.join(root, "spec", "api-provenance.json"))).dig("fizzy", "revision")
  )
  errs.each { |e| warn "ERROR: #{e}" }
  exit 1 unless fresh && errs.empty?
  puts "resource routes hold their invariants"
end
