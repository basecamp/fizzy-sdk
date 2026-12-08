# frozen_string_literal: true

require "cgi/escape"

module Fizzy
  # What {Services::UploadsExtensions#upload} answers: an Active Storage blob
  # whose bytes the storage service has taken. Each field is the create's
  # answer, falling back to what the upload sent.
  #
  # Rich text embeds it by +attachable_sgid+ ({#rich_text_tag}); a card's
  # image takes +signed_id+.
  #
  # Unlike basecamp-sdk's UploadedAttachment, it carries no URL: Fizzy's
  # direct_upload.url can write the file until it expires, and is never
  # handed out.
  #
  # @!attribute [r] signed_id
  #   @return [String] the blob's signed id (a card's +image+)
  # @!attribute [r] attachable_sgid
  #   @return [String] the sgid rich text embeds the file by
  # @!attribute [r] filename
  #   @return [String]
  # @!attribute [r] content_type
  #   @return [String]
  # @!attribute [r] byte_size
  #   @return [Integer]
  UploadedFile = Data.define(:signed_id, :attachable_sgid, :filename, :content_type, :byte_size) do
    # The tag Fizzy's rich text embeds the file with:
    # +<action-text-attachment sgid="…" caption="…"></action-text-attachment>+,
    # the caption only when given. Each attribute value is escaped for an
    # HTML attribute (& < > " ').
    # @param caption [String, nil]
    # @return [String]
    def rich_text_tag(caption = nil)
      caption_attribute = caption.nil? ? "" : %( caption="#{CGI.escapeHTML(caption.to_s)}")
      %(<action-text-attachment sgid="#{CGI.escapeHTML(attachable_sgid.to_s)}"#{caption_attribute}></action-text-attachment>)
    end
  end
end
