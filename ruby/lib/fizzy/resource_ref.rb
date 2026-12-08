# frozen_string_literal: true

module Fizzy
  # A modeled read a URL addresses, and the ids it takes
  # (spec/url-resolution.md "Result"). It is the address the URL spells, not a
  # promise that the record exists: the read finds out.
  #
  # +params+ are keyed by the keyword the generated read method takes, so they
  # splat straight into it beside the account id:
  #
  #   ref.kind       # => :comment
  #   ref.operation  # => "GetComment"
  #   ref.params     # => { card_number: 42, comment_id: "03f5v9zo9qlcwwpyc0ascnikz" }
  #   client.comments.get(account_id: resolved.account_id, **ref.params)
  #
  # @!attribute [r] kind
  #   @return [Symbol] one of {ResourceRoutes::KINDS}, e.g. +:user_data_export+
  # @!attribute [r] operation
  #   @return [String] the generated operation's id, e.g. "GetCard"
  # @!attribute [r] params
  #   @return [Hash{Symbol => Integer, String}] the operation's path labels
  #     other than the account, in the operation's order (frozen). An integer
  #     label (+card_number+) is an Integer; an id label is a 25-character
  #     Fizzy id String.
  # @!attribute [r] anchor
  #   @return [String, nil] the comment the card page was opened scrolled to
  #     (+#comment_<id>+): an unverified comment id, which
  #     +client.comments.get(account_id:, card_number:, comment_id: ref.anchor)+ reads
  ResourceRef = Data.define(:kind, :operation, :params, :anchor) do
    def initialize(kind:, operation:, params:, anchor: nil)
      super(kind: kind, operation: operation.dup.freeze, params: params.dup.freeze, anchor: anchor&.dup&.freeze)
    end

    # @param key [Symbol] a param's keyword, e.g. +:card_number+
    # @return [Integer, String, nil]
    def [](key)
      params[key]
    end
  end
end
