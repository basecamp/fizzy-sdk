# frozen_string_literal: true

module Fizzy
  # A {Client} bound to one Fizzy account, from {Client#for_account}.
  #
  # It carries what an account-scoped act needs beside the client: today that
  # is URL resolution. The generated services stay on {Client} and take
  # +account_id:+ on each call.
  class AccountClient
    # @return [Client] the client this account belongs to
    attr_reader :client

    # @return [String] the account id, as given
    attr_reader :account_id

    # @param client [Client]
    # @param account_id [String, Integer]
    def initialize(client:, account_id:)
      @client = client
      @account_id = account_id.to_s.dup.freeze
    end

    # @return [Config] the client's configuration
    def config
      client.config
    end

    # Resolves a Fizzy URL from outside the program (a pasted card link, a
    # notification's target, a +url+ in a response) to the modeled read it
    # addresses (spec/url-resolution.md). Offline and pure: it sends nothing
    # and calls no hook, and it never guesses from a path's shape.
    #
    # URLs on the base URL's origin resolve, and on every origin of its family:
    # a client on hosted Fizzy (https://fizzy.do or https://app.fizzy.do)
    # accepts both. A self-hosted, staging or local Fizzy's other origins are
    # passed in +origins:+.
    #
    # @example
    #   resolved = account.resolve_url("https://app.fizzy.do/1234567/cards/42")
    #   if resolved.resource? && resolved.resource.kind == :card
    #     client.cards.get(account_id: resolved.account_id, **resolved.resource.params)
    #   end
    #
    # @param url [String] the URL, as received
    # @param origins [Enumerable<String>, String, nil] further origins whose URLs
    #   count as this client's Fizzy: each a scheme and an authority with no
    #   path, using https unless its host is localhost (+localhost+, a
    #   +.localhost+ name, +127.0.0.1+)
    # @return [ResolvedUrl] every outcome is a value
    # @raise [UsageError] for a malformed origin, before +url+ is read
    def resolve_url(url, origins: nil)
      UrlResolver.resolve(url, base_url: config.base_url, account_id: account_id, origins: origins)
    end
  end
end
