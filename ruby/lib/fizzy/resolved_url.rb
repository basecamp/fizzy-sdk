# frozen_string_literal: true

module Fizzy
  # What {AccountClient#resolve_url} found a URL to be (spec/url-resolution.md
  # "Result"). Every outcome is a value; only a malformed +origins:+ argument
  # raises.
  #
  # +outcome+ is one of:
  # - +:resource+ — the URL addresses a modeled read; {#resource} names it.
  # - +:other_account+ — an address in another account; {#account_id} names it,
  #   so the URL can go to that account's client.
  # - +:unrecognized+ — this client's Fizzy, but no modeled read (a list, an
  #   action page, a page no read answers). {#account_id} is set when the path
  #   named this client's account.
  # - +:foreign+ — not one of this client's Fizzy origins.
  # - +:invalid+ — not a URL the resolver will read.
  #
  # @!attribute [r] outcome
  #   @return [Symbol] +:resource+, +:other_account+, +:unrecognized+, +:foreign+ or +:invalid+
  # @!attribute [r] account_id
  #   @return [String, nil] the account the path names, in decimal with no
  #     leading zeros, as Fizzy writes its slug
  # @!attribute [r] resource
  #   @return [ResourceRef, nil] set for +:resource+ only
  ResolvedUrl = Data.define(:outcome, :account_id, :resource) do
    # @return [Array<Symbol>] every outcome, in the contract's order
    def self.outcomes
      %i[resource other_account unrecognized foreign invalid]
    end

    def initialize(outcome:, account_id: nil, resource: nil)
      super(outcome: outcome, account_id: account_id&.dup&.freeze, resource: resource)
    end

    # @return [Boolean] whether the URL addresses a modeled read
    def resource? = outcome == :resource

    # @return [Boolean] whether the URL is an address in another account
    def other_account? = outcome == :other_account

    # @return [Boolean] whether the URL is this client's Fizzy but no modeled read
    def unrecognized? = outcome == :unrecognized

    # @return [Boolean] whether the URL is not on one of this client's origins
    def foreign? = outcome == :foreign

    # @return [Boolean] whether the URL is not one the resolver will read
    def invalid? = outcome == :invalid
  end
end
