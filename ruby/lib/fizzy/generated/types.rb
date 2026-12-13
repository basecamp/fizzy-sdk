# frozen_string_literal: true

# @generated from OpenAPI spec — do not edit by hand
#
# These types provide structured access to API response data.
# Each type is a Data.define (Ruby 3.2+) with keyword initialization.

require "json"
require "time"

module Fizzy
  module Types
    # Decoding and encoding helpers the generated types share.
    module TypeHelpers
      # RFC 3339: a full date, a time with an optional fraction, and an offset.
      # Every field is range-checked before parsing (the day against its
      # month below): Time.iso8601 rolls an out-of-range day, hour or offset
      # minute over into the next one.
      INSTANT = /\A(\d{4})-(\d{2})-(\d{2})T(?:[01]\d|2[0-3]):[0-5]\d:(?:[0-5]\d|60)(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/i

      module_function

      # A format: date-time member as a Time, keeping its fraction and its
      # offset. nil stays nil and a Time passes through; anything that is not
      # an RFC 3339 instant raises ArgumentError naming the member.
      def parse_instant(value, member)
        return value if value.nil? || value.is_a?(Time)

        match = value.is_a?(String) && INSTANT.match(value)
        instant = match && Date.valid_date?(match[1].to_i, match[2].to_i, match[3].to_i, Date::GREGORIAN) && begin
          Time.iso8601(value)
        rescue ArgumentError
          nil # in shape but out of range, e.g. month 13
        end
        instant || raise(ArgumentError, "#{member}: not an RFC 3339 instant: #{value.inspect}")
      end

      # A Time as RFC 3339 in its own offset, with as many fraction digits
      # (none, 3, 6 or 9) as it needs.
      def format_instant(time)
        digits = [ 0, 3, 6 ].find { |d| (time.subsec * (10**d)).denominator == 1 } || 9
        time.iso8601(digits)
      end

      # A decoded value back in its JSON form.
      def wire(value)
        case value
        when Time then format_instant(value)
        when Array then value.map { |item| wire(item) }
        else value.respond_to?(:to_wire) ? value.to_wire : value
        end
      end
    end

    # @generated
    AccessToken = Data.define(:id, :description, :permission, :created_at, :token) do
      # @!attribute [r] permission
      #   @return [String, nil] one of AccessTokenPermission::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          description: data["description"],
          permission: data["permission"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "AccessToken.created_at"),
          token: data["token"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "description" => TypeHelpers.wire(description),
          "permission" => TypeHelpers.wire(permission),
          "created_at" => TypeHelpers.wire(created_at),
          "token" => TypeHelpers.wire(token)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end

      # Every bearer member (x-fizzy-sensitive bearer: true) as [REDACTED];
      # a nil or empty one as itself. The value and the wire are unchanged.
      def inspect
        "#<data #{self.class.name} id=#{id.inspect}, description=#{description.inspect}, permission=#{permission.inspect}, created_at=#{created_at.inspect}, token=#{token.nil? || token.to_s.empty? ? token.inspect : "[REDACTED]"}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(pp)
        pp.text(inspect)
      end
    end

    # What an access token may do.
    # Open: Fizzy can add a value. A value this SDK does not list still decodes,
    # keeps its exact string, and is sent back unchanged.
    #
    # Open enum (x-fizzy-open-enum): the values this SDK knows. A member
    # holding one stays a String, so a value Fizzy adds later is kept as sent.
    # @generated
    module AccessTokenPermission
      READ = "read"
      WRITE = "write"

      # Every value this SDK knows, in spec order.
      ALL = [
        READ,
        WRITE,
      ].freeze
    end

    # @generated
    Account = Data.define(:id, :name, :slug, :created_at, :url, :user) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          name: data["name"],
          slug: data["slug"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "Account.created_at"),
          url: data["url"],
          user: data["user"] && User.from_json(data["user"])
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "name" => TypeHelpers.wire(name),
          "slug" => TypeHelpers.wire(slug),
          "created_at" => TypeHelpers.wire(created_at),
          "url" => TypeHelpers.wire(url),
          "user" => TypeHelpers.wire(user)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    AccountExport = Data.define(:id, :status, :created_at, :download_url) do
      # @!attribute [r] status
      #   @return [String, nil] one of ExportStatus::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          status: data["status"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "AccountExport.created_at"),
          download_url: data["download_url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "status" => TypeHelpers.wire(status),
          "created_at" => TypeHelpers.wire(created_at),
          "download_url" => TypeHelpers.wire(download_url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    AccountSettings = Data.define(:id, :name, :cards_count, :created_at, :auto_postpone_period_in_days) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          name: data["name"],
          cards_count: data["cards_count"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "AccountSettings.created_at"),
          auto_postpone_period_in_days: data["auto_postpone_period_in_days"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "name" => TypeHelpers.wire(name),
          "cards_count" => TypeHelpers.wire(cards_count),
          "created_at" => TypeHelpers.wire(created_at),
          "auto_postpone_period_in_days" => TypeHelpers.wire(auto_postpone_period_in_days)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    Activity = Data.define(:id, :action, :created_at, :description, :particulars, :url, :eventable_type, :eventable, :board, :creator) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          action: data["action"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "Activity.created_at"),
          description: data["description"],
          particulars: data["particulars"] && ActivityParticulars.from_json(data["particulars"]),
          url: data["url"],
          eventable_type: data["eventable_type"],
          eventable: data["eventable"] && ActivityEventable.from_json(data["eventable"]),
          board: data["board"] && Board.from_json(data["board"]),
          creator: data["creator"] && User.from_json(data["creator"])
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "action" => TypeHelpers.wire(action),
          "created_at" => TypeHelpers.wire(created_at),
          "description" => TypeHelpers.wire(description),
          "particulars" => TypeHelpers.wire(particulars),
          "url" => TypeHelpers.wire(url),
          "eventable_type" => TypeHelpers.wire(eventable_type),
          "eventable" => TypeHelpers.wire(eventable),
          "board" => TypeHelpers.wire(board),
          "creator" => TypeHelpers.wire(creator)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    ActivityEventable = Data.define(:id, :number, :title, :status, :description, :description_html, :image_url, :has_attachments, :tags, :closed, :postponed, :golden, :last_active_at, :created_at, :updated_at, :body, :creator, :card, :board, :column, :assignees, :has_more_assignees, :comments_url, :reactions_url, :steps, :url) do
      # @!attribute [r] status
      #   @return [String, nil] one of CardStatus::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @!attribute [r] last_active_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @!attribute [r] updated_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          number: data["number"],
          title: data["title"],
          status: data["status"],
          description: data["description"],
          description_html: data["description_html"],
          image_url: data["image_url"],
          has_attachments: data["has_attachments"],
          tags: data["tags"],
          closed: data["closed"],
          postponed: data["postponed"],
          golden: data["golden"],
          last_active_at: TypeHelpers.parse_instant(data["last_active_at"], "ActivityEventable.last_active_at"),
          created_at: TypeHelpers.parse_instant(data["created_at"], "ActivityEventable.created_at"),
          updated_at: TypeHelpers.parse_instant(data["updated_at"], "ActivityEventable.updated_at"),
          body: data["body"] && RichTextBody.from_json(data["body"]),
          creator: data["creator"] && User.from_json(data["creator"]),
          card: data["card"] && CardRef.from_json(data["card"]),
          board: data["board"] && Board.from_json(data["board"]),
          column: data["column"] && Column.from_json(data["column"]),
          assignees: data["assignees"]&.map { |item| User.from_json(item) },
          has_more_assignees: data["has_more_assignees"],
          comments_url: data["comments_url"],
          reactions_url: data["reactions_url"],
          steps: data["steps"]&.map { |item| Step.from_json(item) },
          url: data["url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "number" => TypeHelpers.wire(number),
          "title" => TypeHelpers.wire(title),
          "status" => TypeHelpers.wire(status),
          "description" => TypeHelpers.wire(description),
          "description_html" => TypeHelpers.wire(description_html),
          "image_url" => TypeHelpers.wire(image_url),
          "has_attachments" => TypeHelpers.wire(has_attachments),
          "tags" => TypeHelpers.wire(tags),
          "closed" => TypeHelpers.wire(closed),
          "postponed" => TypeHelpers.wire(postponed),
          "golden" => TypeHelpers.wire(golden),
          "last_active_at" => TypeHelpers.wire(last_active_at),
          "created_at" => TypeHelpers.wire(created_at),
          "updated_at" => TypeHelpers.wire(updated_at),
          "body" => TypeHelpers.wire(body),
          "creator" => TypeHelpers.wire(creator),
          "card" => TypeHelpers.wire(card),
          "board" => TypeHelpers.wire(board),
          "column" => TypeHelpers.wire(column),
          "assignees" => TypeHelpers.wire(assignees),
          "has_more_assignees" => TypeHelpers.wire(has_more_assignees),
          "comments_url" => TypeHelpers.wire(comments_url),
          "reactions_url" => TypeHelpers.wire(reactions_url),
          "steps" => TypeHelpers.wire(steps),
          "url" => TypeHelpers.wire(url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    ActivityParticulars = Data.define(:assignee_ids, :old_board, :new_board, :old_title, :new_title, :column) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          assignee_ids: data["assignee_ids"],
          old_board: data["old_board"],
          new_board: data["new_board"],
          old_title: data["old_title"],
          new_title: data["new_title"],
          column: data["column"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "assignee_ids" => TypeHelpers.wire(assignee_ids),
          "old_board" => TypeHelpers.wire(old_board),
          "new_board" => TypeHelpers.wire(new_board),
          "old_title" => TypeHelpers.wire(old_title),
          "new_title" => TypeHelpers.wire(new_title),
          "column" => TypeHelpers.wire(column)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    AssignCardRequestContent = Data.define(:assignee_id) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          assignee_id: data["assignee_id"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "assignee_id" => TypeHelpers.wire(assignee_id)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    BadRequestErrorResponseContent = Data.define(:message) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          message: data["message"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "message" => TypeHelpers.wire(message)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    Board = Data.define(:id, :name, :all_access, :created_at, :auto_postpone_period_in_days, :public_description, :public_description_html, :public_url, :user_ids, :url, :creator) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          name: data["name"],
          all_access: data["all_access"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "Board.created_at"),
          auto_postpone_period_in_days: data["auto_postpone_period_in_days"],
          public_description: data["public_description"],
          public_description_html: data["public_description_html"],
          public_url: data["public_url"],
          user_ids: data["user_ids"],
          url: data["url"],
          creator: data["creator"] && User.from_json(data["creator"])
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "name" => TypeHelpers.wire(name),
          "all_access" => TypeHelpers.wire(all_access),
          "created_at" => TypeHelpers.wire(created_at),
          "auto_postpone_period_in_days" => TypeHelpers.wire(auto_postpone_period_in_days),
          "public_description" => TypeHelpers.wire(public_description),
          "public_description_html" => TypeHelpers.wire(public_description_html),
          "public_url" => TypeHelpers.wire(public_url),
          "user_ids" => TypeHelpers.wire(user_ids),
          "url" => TypeHelpers.wire(url),
          "creator" => TypeHelpers.wire(creator)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    BoardAccessUser = Data.define(:id, :name, :role, :active, :email_address, :created_at, :url, :avatar_url, :has_access, :involvement) do
      # @!attribute [r] role
      #   @return [String, nil] one of UserRole::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @!attribute [r] involvement
      #   @return [String, nil] one of BoardInvolvement::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          name: data["name"],
          role: data["role"],
          active: data["active"],
          email_address: data["email_address"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "BoardAccessUser.created_at"),
          url: data["url"],
          avatar_url: data["avatar_url"],
          has_access: data["has_access"],
          involvement: data["involvement"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "name" => TypeHelpers.wire(name),
          "role" => TypeHelpers.wire(role),
          "active" => TypeHelpers.wire(active),
          "email_address" => TypeHelpers.wire(email_address),
          "created_at" => TypeHelpers.wire(created_at),
          "url" => TypeHelpers.wire(url),
          "avatar_url" => TypeHelpers.wire(avatar_url),
          "has_access" => TypeHelpers.wire(has_access),
          "involvement" => TypeHelpers.wire(involvement)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    BoardAccesses = Data.define(:board_id, :all_access, :users) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          board_id: data["board_id"],
          all_access: data["all_access"],
          users: data["users"]&.map { |item| BoardAccessUser.from_json(item) }
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "board_id" => TypeHelpers.wire(board_id),
          "all_access" => TypeHelpers.wire(all_access),
          "users" => TypeHelpers.wire(users)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # How a user follows a board they can access.
    # Open: Fizzy can add a value. A value this SDK does not list still decodes,
    # keeps its exact string, and is sent back unchanged.
    #
    # Open enum (x-fizzy-open-enum): the values this SDK knows. A member
    # holding one stays a String, so a value Fizzy adds later is kept as sent.
    # @generated
    module BoardInvolvement
      ACCESS_ONLY = "access_only"
      WATCHING = "watching"

      # Every value this SDK knows, in spec order.
      ALL = [
        ACCESS_ONLY,
        WATCHING,
      ].freeze
    end

    # @generated
    BulkReadNotificationsRequestContent = Data.define(:notification_ids) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          notification_ids: data["notification_ids"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "notification_ids" => TypeHelpers.wire(notification_ids)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # How often notification emails are bundled.
    # Open: Fizzy can add a value. A value this SDK does not list still decodes,
    # keeps its exact string, and is sent back unchanged.
    #
    # Open enum (x-fizzy-open-enum): the values this SDK knows. A member
    # holding one stays a String, so a value Fizzy adds later is kept as sent.
    # @generated
    module BundleEmailFrequency
      NEVER = "never"
      EVERY_FEW_HOURS = "every_few_hours"
      DAILY = "daily"
      WEEKLY = "weekly"

      # Every value this SDK knows, in spec order.
      ALL = [
        NEVER,
        EVERY_FEW_HOURS,
        DAILY,
        WEEKLY,
      ].freeze
    end

    # @generated
    Card = Data.define(:id, :number, :title, :status, :description, :description_html, :image_url, :has_attachments, :tags, :closed, :postponed, :golden, :last_active_at, :created_at, :url, :board, :column, :creator, :assignees, :has_more_assignees, :comments_url, :reactions_url, :steps) do
      # @!attribute [r] status
      #   @return [String, nil] one of CardStatus::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @!attribute [r] last_active_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          number: data["number"],
          title: data["title"],
          status: data["status"],
          description: data["description"],
          description_html: data["description_html"],
          image_url: data["image_url"],
          has_attachments: data["has_attachments"],
          tags: data["tags"],
          closed: data["closed"],
          postponed: data["postponed"],
          golden: data["golden"],
          last_active_at: TypeHelpers.parse_instant(data["last_active_at"], "Card.last_active_at"),
          created_at: TypeHelpers.parse_instant(data["created_at"], "Card.created_at"),
          url: data["url"],
          board: data["board"] && Board.from_json(data["board"]),
          column: data["column"] && Column.from_json(data["column"]),
          creator: data["creator"] && User.from_json(data["creator"]),
          assignees: data["assignees"]&.map { |item| User.from_json(item) },
          has_more_assignees: data["has_more_assignees"],
          comments_url: data["comments_url"],
          reactions_url: data["reactions_url"],
          steps: data["steps"]&.map { |item| Step.from_json(item) }
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "number" => TypeHelpers.wire(number),
          "title" => TypeHelpers.wire(title),
          "status" => TypeHelpers.wire(status),
          "description" => TypeHelpers.wire(description),
          "description_html" => TypeHelpers.wire(description_html),
          "image_url" => TypeHelpers.wire(image_url),
          "has_attachments" => TypeHelpers.wire(has_attachments),
          "tags" => TypeHelpers.wire(tags),
          "closed" => TypeHelpers.wire(closed),
          "postponed" => TypeHelpers.wire(postponed),
          "golden" => TypeHelpers.wire(golden),
          "last_active_at" => TypeHelpers.wire(last_active_at),
          "created_at" => TypeHelpers.wire(created_at),
          "url" => TypeHelpers.wire(url),
          "board" => TypeHelpers.wire(board),
          "column" => TypeHelpers.wire(column),
          "creator" => TypeHelpers.wire(creator),
          "assignees" => TypeHelpers.wire(assignees),
          "has_more_assignees" => TypeHelpers.wire(has_more_assignees),
          "comments_url" => TypeHelpers.wire(comments_url),
          "reactions_url" => TypeHelpers.wire(reactions_url),
          "steps" => TypeHelpers.wire(steps)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CardRef = Data.define(:id, :url) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          url: data["url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "url" => TypeHelpers.wire(url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # A card's publication state. Whether a card is closed or postponed is its
    # `closed` and `postponed` flags, not this field.
    # Open: Fizzy can add a value. A value this SDK does not list still decodes,
    # keeps its exact string, and is sent back unchanged.
    #
    # Open enum (x-fizzy-open-enum): the values this SDK knows. A member
    # holding one stays a String, so a value Fizzy adds later is kept as sent.
    # @generated
    module CardStatus
      DRAFTED = "drafted"
      PUBLISHED = "published"

      # Every value this SDK knows, in spec order.
      ALL = [
        DRAFTED,
        PUBLISHED,
      ].freeze
    end

    # @generated
    Color = Data.define(:name, :value) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"],
          value: data["value"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name),
          "value" => TypeHelpers.wire(value)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    Column = Data.define(:id, :name, :color, :created_at, :cards_url) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          name: data["name"],
          color: data["color"] && Color.from_json(data["color"]),
          created_at: TypeHelpers.parse_instant(data["created_at"], "Column.created_at"),
          cards_url: data["cards_url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "name" => TypeHelpers.wire(name),
          "color" => TypeHelpers.wire(color),
          "created_at" => TypeHelpers.wire(created_at),
          "cards_url" => TypeHelpers.wire(cards_url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    Comment = Data.define(:id, :created_at, :updated_at, :body, :creator, :card, :reactions_url, :url) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @!attribute [r] updated_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "Comment.created_at"),
          updated_at: TypeHelpers.parse_instant(data["updated_at"], "Comment.updated_at"),
          body: data["body"] && RichTextBody.from_json(data["body"]),
          creator: data["creator"] && User.from_json(data["creator"]),
          card: data["card"] && CardRef.from_json(data["card"]),
          reactions_url: data["reactions_url"],
          url: data["url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "created_at" => TypeHelpers.wire(created_at),
          "updated_at" => TypeHelpers.wire(updated_at),
          "body" => TypeHelpers.wire(body),
          "creator" => TypeHelpers.wire(creator),
          "card" => TypeHelpers.wire(card),
          "reactions_url" => TypeHelpers.wire(reactions_url),
          "url" => TypeHelpers.wire(url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CompleteJoinRequestContent = Data.define(:name) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CompleteSignupRequestContent = Data.define(:full_name) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          full_name: data["full_name"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "full_name" => TypeHelpers.wire(full_name)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateAccessTokenRequestContent = Data.define(:description, :permission) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          description: data["description"],
          permission: data["permission"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "description" => TypeHelpers.wire(description),
          "permission" => TypeHelpers.wire(permission)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateAccessTokenResponseContent = Data.define

    # @generated
    CreateAccountExportResponseContent = Data.define

    # @generated
    CreateBoardRequestContent = Data.define(:name, :all_access, :auto_postpone_period_in_days, :public_description) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"],
          all_access: data["all_access"],
          auto_postpone_period_in_days: data["auto_postpone_period_in_days"],
          public_description: data["public_description"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name),
          "all_access" => TypeHelpers.wire(all_access),
          "auto_postpone_period_in_days" => TypeHelpers.wire(auto_postpone_period_in_days),
          "public_description" => TypeHelpers.wire(public_description)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateBoardResponseContent = Data.define

    # @generated
    CreateCardReactionRequestContent = Data.define(:content) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          content: data["content"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "content" => TypeHelpers.wire(content)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateCardReactionResponseContent = Data.define

    # @generated
    CreateCardRequestContent = Data.define(:title, :board_id, :description, :image, :created_at, :last_active_at) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @!attribute [r] last_active_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          title: data["title"],
          board_id: data["board_id"],
          description: data["description"],
          image: data["image"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "CreateCardRequestContent.created_at"),
          last_active_at: TypeHelpers.parse_instant(data["last_active_at"], "CreateCardRequestContent.last_active_at")
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "title" => TypeHelpers.wire(title),
          "board_id" => TypeHelpers.wire(board_id),
          "description" => TypeHelpers.wire(description),
          "image" => TypeHelpers.wire(image),
          "created_at" => TypeHelpers.wire(created_at),
          "last_active_at" => TypeHelpers.wire(last_active_at)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateCardResponseContent = Data.define

    # @generated
    CreateColumnRequestContent = Data.define(:name, :color) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"],
          color: data["color"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name),
          "color" => TypeHelpers.wire(color)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateColumnResponseContent = Data.define

    # @generated
    CreateCommentReactionRequestContent = Data.define(:content) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          content: data["content"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "content" => TypeHelpers.wire(content)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateCommentReactionResponseContent = Data.define

    # @generated
    CreateCommentRequestContent = Data.define(:body, :created_at) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          body: data["body"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "CreateCommentRequestContent.created_at")
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "body" => TypeHelpers.wire(body),
          "created_at" => TypeHelpers.wire(created_at)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateCommentResponseContent = Data.define

    # @generated
    CreateDirectUploadRequestContent = Data.define(:blob) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          blob: data["blob"] && DirectUploadBlob.from_json(data["blob"])
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "blob" => TypeHelpers.wire(blob)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateDirectUploadResponseContent = Data.define

    # @generated
    CreatePushSubscriptionRequestContent = Data.define(:endpoint, :p256dh_key, :auth_key) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          endpoint: data["endpoint"],
          p256dh_key: data["p256dh_key"],
          auth_key: data["auth_key"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "endpoint" => TypeHelpers.wire(endpoint),
          "p256dh_key" => TypeHelpers.wire(p256dh_key),
          "auth_key" => TypeHelpers.wire(auth_key)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end

      # Every bearer member (x-fizzy-sensitive bearer: true) as [REDACTED];
      # a nil or empty one as itself. The value and the wire are unchanged.
      def inspect
        "#<data #{self.class.name} endpoint=#{endpoint.inspect}, p256dh_key=#{p256dh_key.inspect}, auth_key=#{auth_key.nil? || auth_key.to_s.empty? ? auth_key.inspect : "[REDACTED]"}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(pp)
        pp.text(inspect)
      end
    end

    # @generated
    CreateSessionRequestContent = Data.define(:email_address) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          email_address: data["email_address"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "email_address" => TypeHelpers.wire(email_address)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateSessionResponseContent = Data.define

    # @generated
    CreateStepRequestContent = Data.define(:content, :completed) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          content: data["content"],
          completed: data["completed"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "content" => TypeHelpers.wire(content),
          "completed" => TypeHelpers.wire(completed)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateStepResponseContent = Data.define

    # @generated
    CreateUserDataExportResponseContent = Data.define

    # @generated
    CreateWebhookRequestContent = Data.define(:name, :url, :subscribed_actions) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"],
          url: data["url"],
          subscribed_actions: data["subscribed_actions"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name),
          "url" => TypeHelpers.wire(url),
          "subscribed_actions" => TypeHelpers.wire(subscribed_actions)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    CreateWebhookResponseContent = Data.define

    # @generated
    DataExport = Data.define(:id, :status, :created_at, :download_url) do
      # @!attribute [r] status
      #   @return [String, nil] one of ExportStatus::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          status: data["status"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "DataExport.created_at"),
          download_url: data["download_url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "status" => TypeHelpers.wire(status),
          "created_at" => TypeHelpers.wire(created_at),
          "download_url" => TypeHelpers.wire(download_url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    DirectUpload = Data.define(:id, :key, :filename, :content_type, :byte_size, :checksum, :direct_upload, :signed_id, :attachable_sgid) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          key: data["key"],
          filename: data["filename"],
          content_type: data["content_type"],
          byte_size: data["byte_size"],
          checksum: data["checksum"],
          direct_upload: data["direct_upload"] && DirectUploadMetadata.from_json(data["direct_upload"]),
          signed_id: data["signed_id"],
          attachable_sgid: data["attachable_sgid"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "key" => TypeHelpers.wire(key),
          "filename" => TypeHelpers.wire(filename),
          "content_type" => TypeHelpers.wire(content_type),
          "byte_size" => TypeHelpers.wire(byte_size),
          "checksum" => TypeHelpers.wire(checksum),
          "direct_upload" => TypeHelpers.wire(direct_upload),
          "signed_id" => TypeHelpers.wire(signed_id),
          "attachable_sgid" => TypeHelpers.wire(attachable_sgid)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # A file's metadata, sent to CreateDirectUpload before its bytes go to storage.
    # @generated
    DirectUploadBlob = Data.define(:filename, :content_type, :byte_size, :checksum) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          filename: data["filename"],
          content_type: data["content_type"],
          byte_size: data["byte_size"],
          checksum: data["checksum"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "filename" => TypeHelpers.wire(filename),
          "content_type" => TypeHelpers.wire(content_type),
          "byte_size" => TypeHelpers.wire(byte_size),
          "checksum" => TypeHelpers.wire(checksum)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    DirectUploadMetadata = Data.define(:url, :headers) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          url: data["url"],
          headers: data["headers"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "url" => TypeHelpers.wire(url),
          "headers" => TypeHelpers.wire(headers)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # An export's progress, for an account export and a user's data export alike.
    # Open: Fizzy can add a value. A value this SDK does not list still decodes,
    # keeps its exact string, and is sent back unchanged.
    #
    # Open enum (x-fizzy-open-enum): the values this SDK knows. A member
    # holding one stays a String, so a value Fizzy adds later is kept as sent.
    # @generated
    module ExportStatus
      PENDING = "pending"
      PROCESSING = "processing"
      COMPLETED = "completed"
      FAILED = "failed"

      # Every value this SDK knows, in spec order.
      ALL = [
        PENDING,
        PROCESSING,
        COMPLETED,
        FAILED,
      ].freeze
    end

    # @generated
    ForbiddenErrorResponseContent = Data.define(:message) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          message: data["message"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "message" => TypeHelpers.wire(message)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    GetAccountExportResponseContent = Data.define

    # @generated
    GetAccountSettingsResponseContent = Data.define

    # @generated
    GetBoardResponseContent = Data.define

    # @generated
    GetCardResponseContent = Data.define

    # @generated
    GetColumnResponseContent = Data.define

    # @generated
    GetCommentResponseContent = Data.define

    # @generated
    GetJoinCodeResponseContent = Data.define

    # @generated
    GetMyIdentityResponseContent = Data.define

    # @generated
    GetNotificationSettingsResponseContent = Data.define

    # @generated
    GetNotificationTrayResponseContent = Data.define

    # @generated
    GetStepResponseContent = Data.define

    # @generated
    GetUserDataExportResponseContent = Data.define

    # @generated
    GetUserResponseContent = Data.define

    # @generated
    GetWebhookResponseContent = Data.define

    # @generated
    Identity = Data.define(:id, :name, :email_address, :accounts) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          name: data["name"],
          email_address: data["email_address"],
          accounts: data["accounts"]&.map { |item| Account.from_json(item) }
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "name" => TypeHelpers.wire(name),
          "email_address" => TypeHelpers.wire(email_address),
          "accounts" => TypeHelpers.wire(accounts)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    InternalServerErrorResponseContent = Data.define(:message) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          message: data["message"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "message" => TypeHelpers.wire(message)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    JoinCode = Data.define(:code, :url, :usage_count, :usage_limit, :active) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          code: data["code"],
          url: data["url"],
          usage_count: data["usage_count"],
          usage_limit: data["usage_limit"],
          active: data["active"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "code" => TypeHelpers.wire(code),
          "url" => TypeHelpers.wire(url),
          "usage_count" => TypeHelpers.wire(usage_count),
          "usage_limit" => TypeHelpers.wire(usage_limit),
          "active" => TypeHelpers.wire(active)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    ListAccessTokensResponseContent = Data.define

    # @generated
    ListActivitiesResponseContent = Data.define

    # @generated
    ListBoardAccessesResponseContent = Data.define

    # @generated
    ListBoardsResponseContent = Data.define

    # @generated
    ListCardReactionsResponseContent = Data.define

    # @generated
    ListCardsResponseContent = Data.define

    # @generated
    ListClosedCardsResponseContent = Data.define

    # @generated
    ListColumnCardsResponseContent = Data.define

    # @generated
    ListColumnsResponseContent = Data.define

    # @generated
    ListCommentReactionsResponseContent = Data.define

    # @generated
    ListCommentsResponseContent = Data.define

    # @generated
    ListNotificationsResponseContent = Data.define

    # @generated
    ListPinsResponseContent = Data.define

    # @generated
    ListPostponedCardsResponseContent = Data.define

    # @generated
    ListStepsResponseContent = Data.define

    # @generated
    ListStreamCardsResponseContent = Data.define

    # @generated
    ListTagsResponseContent = Data.define

    # @generated
    ListUsersResponseContent = Data.define

    # @generated
    ListWebhookDeliveriesResponseContent = Data.define

    # @generated
    ListWebhooksResponseContent = Data.define

    # @generated
    MoveCardRequestContent = Data.define(:board_id) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          board_id: data["board_id"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "board_id" => TypeHelpers.wire(board_id)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    MoveCardResponseContent = Data.define

    # @generated
    NotFoundErrorResponseContent = Data.define(:message) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          message: data["message"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "message" => TypeHelpers.wire(message)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    Notification = Data.define(:id, :unread_count, :read, :read_at, :created_at, :source_type, :title, :body, :creator, :card, :url) do
      # @!attribute [r] read_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          unread_count: data["unread_count"],
          read: data["read"],
          read_at: TypeHelpers.parse_instant(data["read_at"], "Notification.read_at"),
          created_at: TypeHelpers.parse_instant(data["created_at"], "Notification.created_at"),
          source_type: data["source_type"],
          title: data["title"],
          body: data["body"],
          creator: data["creator"] && User.from_json(data["creator"]),
          card: data["card"] && NotificationCard.from_json(data["card"]),
          url: data["url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "unread_count" => TypeHelpers.wire(unread_count),
          "read" => TypeHelpers.wire(read),
          "read_at" => TypeHelpers.wire(read_at),
          "created_at" => TypeHelpers.wire(created_at),
          "source_type" => TypeHelpers.wire(source_type),
          "title" => TypeHelpers.wire(title),
          "body" => TypeHelpers.wire(body),
          "creator" => TypeHelpers.wire(creator),
          "card" => TypeHelpers.wire(card),
          "url" => TypeHelpers.wire(url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    NotificationCard = Data.define(:id, :number, :title, :status, :board_name, :closed, :postponed, :url, :column) do
      # @!attribute [r] status
      #   @return [String, nil] one of CardStatus::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          number: data["number"],
          title: data["title"],
          status: data["status"],
          board_name: data["board_name"],
          closed: data["closed"],
          postponed: data["postponed"],
          url: data["url"],
          column: data["column"] && Column.from_json(data["column"])
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "number" => TypeHelpers.wire(number),
          "title" => TypeHelpers.wire(title),
          "status" => TypeHelpers.wire(status),
          "board_name" => TypeHelpers.wire(board_name),
          "closed" => TypeHelpers.wire(closed),
          "postponed" => TypeHelpers.wire(postponed),
          "url" => TypeHelpers.wire(url),
          "column" => TypeHelpers.wire(column)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    NotificationSettings = Data.define(:bundle_email_frequency) do
      # @!attribute [r] bundle_email_frequency
      #   @return [String, nil] one of BundleEmailFrequency::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          bundle_email_frequency: data["bundle_email_frequency"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "bundle_email_frequency" => TypeHelpers.wire(bundle_email_frequency)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    PendingAuthentication = Data.define(:pending_authentication_token) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          pending_authentication_token: data["pending_authentication_token"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "pending_authentication_token" => TypeHelpers.wire(pending_authentication_token)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end

      # Every bearer member (x-fizzy-sensitive bearer: true) as [REDACTED];
      # a nil or empty one as itself. The value and the wire are unchanged.
      def inspect
        "#<data #{self.class.name} pending_authentication_token=#{pending_authentication_token.nil? || pending_authentication_token.to_s.empty? ? pending_authentication_token.inspect : "[REDACTED]"}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(pp)
        pp.text(inspect)
      end
    end

    # @generated
    PublishBoardResponseContent = Data.define

    # @generated
    RateLimitErrorResponseContent = Data.define(:message) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          message: data["message"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "message" => TypeHelpers.wire(message)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    Reaction = Data.define(:id, :content, :reacter, :url) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          content: data["content"],
          reacter: data["reacter"] && User.from_json(data["reacter"]),
          url: data["url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "content" => TypeHelpers.wire(content),
          "reacter" => TypeHelpers.wire(reacter),
          "url" => TypeHelpers.wire(url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    RedeemMagicLinkRequestContent = Data.define(:code) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          code: data["code"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "code" => TypeHelpers.wire(code)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end

      # Every bearer member (x-fizzy-sensitive bearer: true) as [REDACTED];
      # a nil or empty one as itself. The value and the wire are unchanged.
      def inspect
        "#<data #{self.class.name} code=#{code.nil? || code.to_s.empty? ? code.inspect : "[REDACTED]"}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(pp)
        pp.text(inspect)
      end
    end

    # @generated
    RedeemMagicLinkResponseContent = Data.define

    # @generated
    RegisterDeviceRequestContent = Data.define(:token, :platform, :name) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          token: data["token"],
          platform: data["platform"],
          name: data["name"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "token" => TypeHelpers.wire(token),
          "platform" => TypeHelpers.wire(platform),
          "name" => TypeHelpers.wire(name)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end

      # Every bearer member (x-fizzy-sensitive bearer: true) as [REDACTED];
      # a nil or empty one as itself. The value and the wire are unchanged.
      def inspect
        "#<data #{self.class.name} token=#{token.nil? || token.to_s.empty? ? token.inspect : "[REDACTED]"}, platform=#{platform.inspect}, name=#{name.inspect}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(pp)
        pp.text(inspect)
      end
    end

    # @generated
    RequestEmailAddressChangeRequestContent = Data.define(:email_address) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          email_address: data["email_address"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "email_address" => TypeHelpers.wire(email_address)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    RichTextBody = Data.define(:plain_text, :html) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          plain_text: data["plain_text"],
          html: data["html"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "plain_text" => TypeHelpers.wire(plain_text),
          "html" => TypeHelpers.wire(html)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    SearchCardsResponseContent = Data.define

    # @generated
    SessionAuthorization = Data.define(:session_token, :requires_signup_completion) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          session_token: data["session_token"],
          requires_signup_completion: data["requires_signup_completion"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "session_token" => TypeHelpers.wire(session_token),
          "requires_signup_completion" => TypeHelpers.wire(requires_signup_completion)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end

      # Every bearer member (x-fizzy-sensitive bearer: true) as [REDACTED];
      # a nil or empty one as itself. The value and the wire are unchanged.
      def inspect
        "#<data #{self.class.name} session_token=#{session_token.nil? || session_token.to_s.empty? ? session_token.inspect : "[REDACTED]"}, requires_signup_completion=#{requires_signup_completion.inspect}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(pp)
        pp.text(inspect)
      end
    end

    # @generated
    Step = Data.define(:id, :content, :completed) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          content: data["content"],
          completed: data["completed"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "content" => TypeHelpers.wire(content),
          "completed" => TypeHelpers.wire(completed)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    StringMap = Data.define

    # @generated
    Tag = Data.define(:id, :title, :created_at, :url) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          title: data["title"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "Tag.created_at"),
          url: data["url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "title" => TypeHelpers.wire(title),
          "created_at" => TypeHelpers.wire(created_at),
          "url" => TypeHelpers.wire(url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    TagCardRequestContent = Data.define(:tag_title) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          tag_title: data["tag_title"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "tag_title" => TypeHelpers.wire(tag_title)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    TriageCardRequestContent = Data.define(:column_id) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          column_id: data["column_id"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "column_id" => TypeHelpers.wire(column_id)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UnauthorizedErrorResponseContent = Data.define(:message) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          message: data["message"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "message" => TypeHelpers.wire(message)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateAccountEntropyRequestContent = Data.define(:auto_postpone_period_in_days) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          auto_postpone_period_in_days: data["auto_postpone_period_in_days"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "auto_postpone_period_in_days" => TypeHelpers.wire(auto_postpone_period_in_days)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateAccountEntropyResponseContent = Data.define

    # @generated
    UpdateAccountSettingsRequestContent = Data.define(:name) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateBoardEntropyRequestContent = Data.define(:auto_postpone_period_in_days) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          auto_postpone_period_in_days: data["auto_postpone_period_in_days"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "auto_postpone_period_in_days" => TypeHelpers.wire(auto_postpone_period_in_days)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateBoardEntropyResponseContent = Data.define

    # @generated
    UpdateBoardInvolvementRequestContent = Data.define(:involvement) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          involvement: data["involvement"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "involvement" => TypeHelpers.wire(involvement)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateBoardRequestContent = Data.define(:name, :all_access, :auto_postpone_period_in_days, :public_description, :user_ids) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"],
          all_access: data["all_access"],
          auto_postpone_period_in_days: data["auto_postpone_period_in_days"],
          public_description: data["public_description"],
          user_ids: data["user_ids"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name),
          "all_access" => TypeHelpers.wire(all_access),
          "auto_postpone_period_in_days" => TypeHelpers.wire(auto_postpone_period_in_days),
          "public_description" => TypeHelpers.wire(public_description),
          "user_ids" => TypeHelpers.wire(user_ids)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateBoardResponseContent = Data.define

    # @generated
    UpdateCardRequestContent = Data.define(:title, :description, :image, :created_at) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          title: data["title"],
          description: data["description"],
          image: data["image"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "UpdateCardRequestContent.created_at")
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "title" => TypeHelpers.wire(title),
          "description" => TypeHelpers.wire(description),
          "image" => TypeHelpers.wire(image),
          "created_at" => TypeHelpers.wire(created_at)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateCardResponseContent = Data.define

    # @generated
    UpdateColumnRequestContent = Data.define(:name, :color) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"],
          color: data["color"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name),
          "color" => TypeHelpers.wire(color)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateColumnResponseContent = Data.define

    # @generated
    UpdateCommentRequestContent = Data.define(:body) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          body: data["body"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "body" => TypeHelpers.wire(body)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateCommentResponseContent = Data.define

    # @generated
    UpdateJoinCodeRequestContent = Data.define(:usage_limit) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          usage_limit: data["usage_limit"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "usage_limit" => TypeHelpers.wire(usage_limit)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateMyTimezoneRequestContent = Data.define(:timezone_name) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          timezone_name: data["timezone_name"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "timezone_name" => TypeHelpers.wire(timezone_name)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateNotificationSettingsRequestContent = Data.define(:bundle_email_frequency) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          bundle_email_frequency: data["bundle_email_frequency"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "bundle_email_frequency" => TypeHelpers.wire(bundle_email_frequency)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateStepRequestContent = Data.define(:content, :completed) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          content: data["content"],
          completed: data["completed"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "content" => TypeHelpers.wire(content),
          "completed" => TypeHelpers.wire(completed)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateStepResponseContent = Data.define

    # @generated
    UpdateUserRequestContent = Data.define(:name, :avatar) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"],
          avatar: data["avatar"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name),
          "avatar" => TypeHelpers.wire(avatar)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateUserResponseContent = Data.define

    # @generated
    UpdateUserRoleRequestContent = Data.define(:role) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          role: data["role"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "role" => TypeHelpers.wire(role)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateWebhookRequestContent = Data.define(:name, :subscribed_actions) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          name: data["name"],
          subscribed_actions: data["subscribed_actions"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "name" => TypeHelpers.wire(name),
          "subscribed_actions" => TypeHelpers.wire(subscribed_actions)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    UpdateWebhookResponseContent = Data.define

    # @generated
    User = Data.define(:id, :name, :role, :active, :email_address, :created_at, :url, :avatar_url) do
      # @!attribute [r] role
      #   @return [String, nil] one of UserRole::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          name: data["name"],
          role: data["role"],
          active: data["active"],
          email_address: data["email_address"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "User.created_at"),
          url: data["url"],
          avatar_url: data["avatar_url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "name" => TypeHelpers.wire(name),
          "role" => TypeHelpers.wire(role),
          "active" => TypeHelpers.wire(active),
          "email_address" => TypeHelpers.wire(email_address),
          "created_at" => TypeHelpers.wire(created_at),
          "url" => TypeHelpers.wire(url),
          "avatar_url" => TypeHelpers.wire(avatar_url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # A user's role in the account.
    # Open: Fizzy can add a value. A value this SDK does not list still decodes,
    # keeps its exact string, and is sent back unchanged.
    #
    # Open enum (x-fizzy-open-enum): the values this SDK knows. A member
    # holding one stays a String, so a value Fizzy adds later is kept as sent.
    # @generated
    module UserRole
      OWNER = "owner"
      ADMIN = "admin"
      MEMBER = "member"
      SYSTEM = "system"

      # Every value this SDK knows, in spec order.
      ALL = [
        OWNER,
        ADMIN,
        MEMBER,
        SYSTEM,
      ].freeze
    end

    # @generated
    ValidationErrorResponseContent = Data.define(:message, :errors) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          message: data["message"],
          errors: data["errors"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "message" => TypeHelpers.wire(message),
          "errors" => TypeHelpers.wire(errors)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    Webhook = Data.define(:id, :name, :payload_url, :url, :subscribed_actions, :signing_secret, :active, :created_at, :updated_at, :board) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @!attribute [r] updated_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          name: data["name"],
          payload_url: data["payload_url"],
          url: data["url"],
          subscribed_actions: data["subscribed_actions"],
          signing_secret: data["signing_secret"],
          active: data["active"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "Webhook.created_at"),
          updated_at: TypeHelpers.parse_instant(data["updated_at"], "Webhook.updated_at"),
          board: data["board"] && Board.from_json(data["board"])
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "name" => TypeHelpers.wire(name),
          "payload_url" => TypeHelpers.wire(payload_url),
          "url" => TypeHelpers.wire(url),
          "subscribed_actions" => TypeHelpers.wire(subscribed_actions),
          "signing_secret" => TypeHelpers.wire(signing_secret),
          "active" => TypeHelpers.wire(active),
          "created_at" => TypeHelpers.wire(created_at),
          "updated_at" => TypeHelpers.wire(updated_at),
          "board" => TypeHelpers.wire(board)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end

      # Every bearer member (x-fizzy-sensitive bearer: true) as [REDACTED];
      # a nil or empty one as itself. The value and the wire are unchanged.
      def inspect
        "#<data #{self.class.name} id=#{id.inspect}, name=#{name.inspect}, payload_url=#{payload_url.inspect}, url=#{url.inspect}, subscribed_actions=#{subscribed_actions.inspect}, signing_secret=#{signing_secret.nil? || signing_secret.to_s.empty? ? signing_secret.inspect : "[REDACTED]"}, active=#{active.inspect}, created_at=#{created_at.inspect}, updated_at=#{updated_at.inspect}, board=#{board.inspect}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(pp)
        pp.text(inspect)
      end
    end

    # @generated
    WebhookDelivery = Data.define(:id, :state, :created_at, :updated_at, :request, :response, :event) do
      # @!attribute [r] state
      #   @return [String, nil] one of WebhookDeliveryState::ALL, or a value Fizzy added since (open enum: kept as sent)
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @!attribute [r] updated_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          state: data["state"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "WebhookDelivery.created_at"),
          updated_at: TypeHelpers.parse_instant(data["updated_at"], "WebhookDelivery.updated_at"),
          request: data["request"] && WebhookDeliveryRequest.from_json(data["request"]),
          response: data["response"] && WebhookDeliveryResponse.from_json(data["response"]),
          event: data["event"] && WebhookDeliveryEvent.from_json(data["event"])
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "state" => TypeHelpers.wire(state),
          "created_at" => TypeHelpers.wire(created_at),
          "updated_at" => TypeHelpers.wire(updated_at),
          "request" => TypeHelpers.wire(request),
          "response" => TypeHelpers.wire(response),
          "event" => TypeHelpers.wire(event)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    WebhookDeliveryEvent = Data.define(:id, :action, :created_at, :creator, :eventable) do
      # @!attribute [r] created_at
      #   @return [Time, nil] instant (format: date-time, RFC 3339 on the wire)
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          action: data["action"],
          created_at: TypeHelpers.parse_instant(data["created_at"], "WebhookDeliveryEvent.created_at"),
          creator: data["creator"] && WebhookDeliveryEventCreator.from_json(data["creator"]),
          eventable: data["eventable"] && WebhookDeliveryEventEventable.from_json(data["eventable"])
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "action" => TypeHelpers.wire(action),
          "created_at" => TypeHelpers.wire(created_at),
          "creator" => TypeHelpers.wire(creator),
          "eventable" => TypeHelpers.wire(eventable)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    WebhookDeliveryEventCreator = Data.define(:id, :name) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          id: data["id"],
          name: data["name"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "id" => TypeHelpers.wire(id),
          "name" => TypeHelpers.wire(name)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    WebhookDeliveryEventEventable = Data.define(:type, :id, :url) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          type: data["type"],
          id: data["id"],
          url: data["url"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "type" => TypeHelpers.wire(type),
          "id" => TypeHelpers.wire(id),
          "url" => TypeHelpers.wire(url)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # @generated
    WebhookDeliveryResponse = Data.define(:code, :error) do
      # @param data [Hash] raw JSON response
      def self.from_json(data)
        new(
          code: data["code"],
          error: data["error"]
        )
      end

      # The JSON object this decodes from: instants as RFC 3339, nested types
      # as objects, absent (nil) members left out.
      # @return [Hash]
      def to_wire
        {
          "code" => TypeHelpers.wire(code),
          "error" => TypeHelpers.wire(error)
        }.compact
      end

      def to_json(*args)
        to_wire.to_json(*args)
      end
    end

    # A webhook delivery's progress.
    # Open: Fizzy can add a value. A value this SDK does not list still decodes,
    # keeps its exact string, and is sent back unchanged.
    #
    # Open enum (x-fizzy-open-enum): the values this SDK knows. A member
    # holding one stays a String, so a value Fizzy adds later is kept as sent.
    # @generated
    module WebhookDeliveryState
      PENDING = "pending"
      IN_PROGRESS = "in_progress"
      COMPLETED = "completed"
      ERRORED = "errored"

      # Every value this SDK knows, in spec order.
      ALL = [
        PENDING,
        IN_PROGRESS,
        COMPLETED,
        ERRORED,
      ].freeze
    end

  end
end
