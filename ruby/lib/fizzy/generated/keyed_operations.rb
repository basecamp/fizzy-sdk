# frozen_string_literal: true

module Fizzy
  # The POST operations the spec does not mark idempotent, each with the
  # retry block it declares. A call of one carries an Idempotency-Key, and
  # retries under its block only while the client's API origin honours
  # keys (README, "Idempotency keys").
  #
  # @generated from OpenAPI spec and behavior-model.json
  module KeyedOperations
    BLOCKS = {
      "AssignCard" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "BulkReadNotifications" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CompleteJoin" => { max_attempts: 1, retry_on: [], base_delay_ms: nil, backoff: nil }.freeze,
      "CompleteSignup" => { max_attempts: 1, retry_on: [], base_delay_ms: nil, backoff: nil }.freeze,
      "ConfirmEmailAddressChange" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateAccessToken" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateAccountExport" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateBoard" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateCard" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateCardReaction" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateColumn" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateComment" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateCommentReaction" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateDirectUpload" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreatePushSubscription" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateSession" => { max_attempts: 1, retry_on: [], base_delay_ms: nil, backoff: nil }.freeze,
      "CreateStep" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateUserDataExport" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "CreateWebhook" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "MoveColumnLeft" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "MoveColumnRight" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "PostponeCard" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "PublishCard" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "RedeemMagicLink" => { max_attempts: 1, retry_on: [], base_delay_ms: nil, backoff: nil }.freeze,
      "RegisterDevice" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "RequestEmailAddressChange" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "SelfAssignCard" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "TagCard" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze,
      "TriageCard" => { max_attempts: 3, retry_on: [429, 503], base_delay_ms: 1000, backoff: "exponential" }.freeze
    }.freeze
  end
end
