# frozen_string_literal: true

module Fizzy
  # One page of a link-paginated list, read with exactly one request by an
  # operation's page sibling (+list_page+, +list_column_cards_page+, ...).
  #
  # Where the walking method (+list+) follows every +Link: rel="next"+ and
  # flattens the collection, a page sibling answers one page and hands back
  # {#next}: the continuation for the page after it. The continuation is a
  # plain String, so a caller can persist it and pass the same string back to
  # the same page sibling later as +continuation:+. It is opaque: its form may
  # change, and nothing but the page sibling of the operation that produced it
  # should read it. See the README, "Single-page reads".
  #
  # A Page is an immutable value: it and its items array are frozen. It is
  # Enumerable over {#items}; like any Ruby object it is truthy whatever its
  # item count, so test {#has_next?} or +items.empty?+, never the page itself.
  #
  # @example
  #   page = client.boards.list_page(account_id: "12345")
  #   page.each { |board| puts board["name"] }
  #   store[:boards_next] = page.next # a String, or nil on the last page
  #
  #   page = client.boards.list_page(account_id: "12345", continuation: store[:boards_next])
  class Page
    include Enumerable

    # @return [Array<Hash>] this page's items, decoded as the walk decodes them (frozen)
    attr_reader :items

    # @return [String, nil] the continuation for the next page (an absolute URL
    #   string); nil on the last page
    attr_reader :next

    # @return [Integer, nil] the X-Total-Count header; nil when the response
    #   carried none (Fizzy sends none today)
    attr_reader :total_count

    # @param items [Array<Hash>] the page's items
    # @param next_continuation [String, nil] the continuation for the next page
    # @param total_count [Integer, nil] X-Total-Count, or nil when absent
    def initialize(items:, next_continuation:, total_count:)
      @items = items.dup.freeze
      @next = next_continuation&.dup&.freeze
      @total_count = total_count
      freeze
    end

    # @return [Boolean] whether a next page exists ({#next} is not nil)
    def has_next?
      !@next.nil?
    end

    # Yields each item of this page.
    # @yield [Hash] each item
    # @return [Enumerator, self]
    def each(&block)
      if block
        @items.each(&block)
        self
      else
        enum_for(:each) { @items.size }
      end
    end

    # @return [Integer] the number of items on this page
    def size
      @items.size
    end
  end
end
