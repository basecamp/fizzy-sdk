# frozen_string_literal: true

module Fizzy
  module Services
    # Every literal segment of the API's routes, a trailing .json removed:
    # what LoggerHooks keeps of a URL's path, printing any other segment as *.
    #
    # @generated from OpenAPI spec
    module RouteLiterals
      SEGMENTS = %w[
        access_tokens
        accesses
        account
        activation
        active_storage
        activities
        assignments
        avatar
        board
        boards
        bulk_reading
        cards
        closed
        closure
        columns
        comments
        completion
        confirmation
        data_exports
        deliveries
        devices
        direct_uploads
        email_addresses
        entropy
        exports
        goldness
        identity
        image
        involvement
        join_code
        joins
        left_position
        magic_link
        my
        not_now
        notifications
        pin
        pins
        publication
        publish
        push_subscriptions
        rails
        reactions
        reading
        right_position
        role
        search
        self_assignment
        session
        settings
        signup
        steps
        stream
        taggings
        tags
        timezone
        tray
        triage
        users
        watch
        webhooks
      ].freeze
    end
  end
end
