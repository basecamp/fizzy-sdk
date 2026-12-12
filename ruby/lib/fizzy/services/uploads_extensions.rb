# frozen_string_literal: true

require "json"
require "pathname"
require "uri"

module Fizzy
  module Services
    # The one-call upload, prepended onto the generated {UploadsService} (see
    # the +on_load+ hook in +fizzy.rb+). A composite over the generated
    # +create_direct+ (CreateDirectUpload) and the storage hop
    # ({Http#put_direct_upload}). Ported from basecamp-sdk's
    # AttachmentsExtensions#upload (#1159, #1187), with Fizzy's departures:
    #
    # - No UploadDirectUpload operation: Fizzy has no API route for the PUT,
    #   so the composite follows the create's +direct_upload.url+ (basecamp
    #   never follows it), with none of the API stack aboard.
    # - Content-MD5 is not optional: Active Storage's create requires the
    #   checksum, so every source is hashed before the create, and a stream
    #   that can be read only once is a usage error before any request rather
    #   than being buffered.
    # - No 24-hour window and no 507 hint. The URL's lifetime is the
    #   server's (Fizzy sets 48 hours, configurable), so nothing here names one.
    # - The PUT is resent on a network failure or 429/502/503/504 under the
    #   client's retry settings (basecamp's Ruby PUT is sent once and hands
    #   back a PendingUpload): Active Storage fixed the key at create, and the
    #   Content-MD5 names the bytes, so a resend is safe.
    # - It answers an {UploadedFile}, embedded with +<action-text-attachment>+.
    #
    # And the two-hop download ({#download}, README "Downloads"): hop 1 over
    # the API stack ({Http#download_hop}), hop 2 over the upload's storage
    # connection ({Http#fetch_signed_download}). Not an operation: the URLs
    # are the server's (a +download_url+, an +avatar_url+), so no path is
    # built here.
    module UploadsExtensions
      # The content type a filename's extension names, for a caller who gave
      # none; an unknown extension is sent as application/octet-stream rather
      # than guessed at. (basecamp-sdk's table.)
      CONTENT_TYPES = {
        ".png" => "image/png", ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".gif" => "image/gif",
        ".webp" => "image/webp", ".heic" => "image/heic", ".svg" => "image/svg+xml", ".bmp" => "image/bmp",
        ".tif" => "image/tiff", ".tiff" => "image/tiff", ".pdf" => "application/pdf",
        ".txt" => "text/plain", ".md" => "text/markdown", ".csv" => "text/csv", ".html" => "text/html",
        ".json" => "application/json", ".xml" => "application/xml", ".zip" => "application/zip",
        ".gz" => "application/gzip", ".doc" => "application/msword",
        ".docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        ".xls" => "application/vnd.ms-excel",
        ".xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        ".ppt" => "application/vnd.ms-powerpoint",
        ".pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        ".key" => "application/vnd.apple.keynote", ".pages" => "application/vnd.apple.pages",
        ".numbers" => "application/vnd.apple.numbers", ".mp3" => "audio/mpeg", ".m4a" => "audio/mp4",
        ".wav" => "audio/wav", ".mp4" => "video/mp4", ".mov" => "video/quicktime", ".webm" => "video/webm"
      }.freeze
      DEFAULT_CONTENT_TYPE = "application/octet-stream"

      # Uploads a file in one call: hashes it, creates a direct upload
      # (CreateDirectUpload), then PUTs the bytes to the +direct_upload.url+
      # the create answered, with its headers.
      #
      # +source+ is one of:
      # * a String: the file's bytes; +filename:+ is required
      # * a Pathname: a file on disk, read as it is sent; +filename+ defaults
      #   to its basename
      # * a File: the same, from its current position
      # * another IO that can seek (a StringIO, a Tempfile): read from where it
      #   stands, and sought back there for each resend; +filename:+ is
      #   required, and +byte_size:+ when it can't say its size
      # * a {Fizzy::RequestBody}: a stream factory is opened once to hash and
      #   once per attempt, so it must yield the same bytes each time; a
      #   stream of unknown length needs +byte_size:+
      #
      # An IO that cannot seek (a pipe, a socket, $stdin) is refused: the
      # create needs its checksum, and the SDK never buffers a stream to take
      # one. So is a source whose length is unknown, an empty filename, and
      # a source that yields a different number of bytes than +byte_size:+.
      # Each is a {UsageError} before any request.
      #
      # The create is the generated call: it carries +request_options+ and
      # fires the hooks as any call does, and is not retried. Its answer is
      # checked before any PUT: no signed_id, attachable_sgid or
      # direct_upload.url is an {APIError}; a URL that is not absolute, carries
      # userinfo, or is plain http off localhost and the client's
      # development_http_hosts is a {UsageError}.
      #
      # The PUT carries no credential and none of +request_options+, fires no
      # hooks, follows no redirect (a 3xx is an {APIError} carrying its
      # status), and is resent from the first byte with the same headers on a
      # network failure or 429/502/503/504 under the client's retry settings.
      # A 403, 404 or 422 from it gets a hint. The URL is a write credential
      # until it expires, so no error renders more than its origin.
      #
      # When the PUT fails, the blob the create made stays unattached, and
      # Active Storage purges it in time; start a new upload.
      #
      # @param source [String, Pathname, IO, Fizzy::RequestBody]
      # @param account_id [String] the account the file is uploaded to
      # @param filename [String, nil] the file's name; defaults to a file's own
      # @param content_type [String, nil] defaults to a RequestBody's own, then
      #   the type the filename's extension names, else
      #   application/octet-stream; an empty string is unset
      # @param byte_size [Integer, nil] the source's exact length, for a stream
      # @param on_progress [#call, nil] called with (sent, total) as the PUT
      #   sends; a resend starts again from (0, total), and the last call is
      #   (total, total), (0, 0) for an empty file. Defaults to a
      #   RequestBody's own
      # @param request_options [RequestOptions, nil] per-call options for the
      #   create; never sent on the PUT
      # @return [Fizzy::UploadedFile]
      # @raise [Fizzy::UsageError] on a source it cannot hash, size, name or
      #   read again, or an unusable direct_upload.url
      # @raise [Fizzy::Error] the create's or the PUT's failure
      def upload(source, account_id:, filename: nil, content_type: nil, byte_size: nil, on_progress: nil,
        request_options: nil)
        raise UsageError.new("upload on_progress must respond to #call") \
          unless on_progress.nil? || on_progress.respond_to?(:call)

        body, default_filename = upload_body(source, byte_size)
        name = filename.nil? || filename.to_s.empty? ? default_filename : filename.to_s
        raise UsageError.new("upload needs a filename for bytes or a stream") if name.nil? || name.empty?

        type = [ content_type, body.content_type ].map(&:to_s).find { |t| !t.empty? } || content_type_for(name)
        callback = on_progress || body.on_progress
        RequestOptions.check!(request_options)
        size, checksum = measure(body, byte_size)
        # A second opening before the create, so a source that opens once
        # and no more, or opens again empty, fails before anything is staged;
        # the first PUT sends it, its first chunk included.
        first_io = body.bytes? ? nil : probe(body, size)
        created = nil
        reported = -1
        begin
          created = create(account_id, name, size, type, checksum, request_options)
          url, headers = direct_upload_target(created)

          progress = callback && lambda { |sent, total|
            reported = sent
            callback.call(sent, total)
          }
          handed, first_io = first_io, nil
          http.put_direct_upload(url, headers: headers, body: body, length: size, on_progress: progress,
            first_io: handed)
        ensure
          close_quietly(body, first_io) if first_io
        end
        # An empty file, or a body sent whole, still tells the caller it finished.
        callback.call(size, size) if callback && reported < size

        UploadedFile.new(
          signed_id: created["signed_id"],
          attachable_sgid: created["attachable_sgid"],
          filename: created["filename"].is_a?(String) ? created["filename"] : name,
          content_type: created["content_type"].is_a?(String) ? created["content_type"] : type,
          byte_size: created["byte_size"].is_a?(Integer) ? created["byte_size"] : size
        )
      end

      # Downloads a file Fizzy serves behind an authenticated URL (README
      # "Downloads"): a rich-text attachment's +download_url+, a user's
      # +avatar_url+, and the like, as a path ("/1234/...") or an absolute
      # URL. An absolute http(s) URL is sent to the client's own base URL, its
      # path and query kept (its origin replaced, its fragment dropped), so
      # the credential never leaves the API origin. Anything else (empty, a
      # relative path, "//host/...", another scheme) is a {UsageError} before
      # any request.
      #
      # Hop 1 is an authenticated GET with the credential and User-Agent
      # alone: no Accept, no request options, no ETag store, no redirect
      # followed. It is resent on a network failure and 429/502/503/504 under
      # the client's retry settings, Retry-After honoured; a 500 is neither
      # resent nor retryable. Under an app executor it is one execute
      # (operation id "UploadsDownload"), whose RetryPolicy leaves out 500; if
      # the executor followed the redirect itself, its 2xx is the file. Hooks
      # see the URL's origin alone, and no error renders its path or query.
      #
      # - A 2xx is the file.
      # - A redirect's Location, resolved against hop 1's URL, is the signed
      #   storage URL. A same-origin Location at /session or under it is an
      #   {AuthError} (the session has lapsed), with no hop 2. A missing or
      #   unparsable Location, one carrying userinfo, or one that isn't https
      #   (plain http only where the client's base-URL policy allows it) is an
      #   {APIError} carrying the 3xx status and none of the Location.
      # - Any other status gets the usual mapping.
      #
      # Hop 2 is one GET to that URL through the storage connection the
      # upload's PUT uses (+storage_faraday:+ included), with the User-Agent
      # alone: no credential, executor, hooks or request options. It is never
      # resent; a redirect is an {APIError} ("redirect N on the signed download
      # hop is not followed"), and any other non-2xx is an {APIError}
      # ("download failed with status N") whose body is not read. It is
      # bounded wherever no bytes move, never as a whole: 30 seconds for the
      # TCP connect and 10 for each TLS handshake, then two minutes for the
      # storage service to answer and for each read of the body to get a
      # byte. Time the caller spends between reads isn't counted. A stall is
      # a retryable {NetworkError} naming its phase and the URL's origin.
      #
      # @example
      #   client.uploads.download(attachment_url) do |file|
      #     File.open(file.filename, "wb") { |out| IO.copy_stream(file.body, out) }
      #   end
      # @param url [String] a path on the API origin, or an absolute http(s) URL
      # @yieldparam result [Fizzy::DownloadResult] the body is closed when the
      #   block returns or raises
      # @return [Fizzy::DownloadResult] without a block: close its body; with
      #   one, what the block returns
      # @raise [Fizzy::UsageError] on a URL that is neither a path nor an
      #   absolute http(s) URL
      # @raise [Fizzy::Error] either hop's failure
      def download(url)
        target = download_target(url)
        filename = download_filename(target)
        answer = http.download_hop(target)
        result = if answer.error
          raise answer.error, cause: nil
        elsif answer.body
          DownloadResult.new(body: DownloadBody.new(answer.body), content_type: answer.headers["Content-Type"],
            content_length: download_length(answer.headers), filename: filename)
        else
          head, stream = http.fetch_signed_download(download_location(target, answer))
          DownloadResult.new(body: DownloadBody.new(stream), content_type: head.headers["Content-Type"],
            content_length: download_length(head.headers), filename: filename)
        end
        if block_given?
          begin
            yield result
          ensure
            result.body.close
          end
        else
          result
        end
      end

      private

      # The generated create. An answer that isn't JSON is an APIError of
      # fixed text, raised with no cause: the parser's message quotes the
      # body, which carries the signed URL.
      def create(account_id, name, size, type, checksum, request_options)
        parsed = true
        created = begin
          create_direct(account_id: account_id,
            blob: { filename: name, byte_size: size, content_type: type, checksum: checksum },
            request_options: request_options)
        rescue JSON::ParserError
          parsed = false
        end
        raise APIError.new("CreateDirectUpload answered something other than JSON"), cause: nil unless parsed

        created
      end

      # The source as a RequestBody that can be read more than once, the
      # length the caller declared or the source states (nil when neither),
      # and the filename it implies.
      # Opens the source again and reads its first chunk, which the returned
      # reader yields first. A nonempty upload whose second opening reads
      # nothing, or an empty one whose second opening has a byte, would send
      # other bytes than it declared; either fails here, before the create.
      def probe(body, size)
        io = body.open
        head = first_chunk(body, io, size)
        # An empty upload's PUT sends "" and never reads its opening, so it
        # is closed here, where a failing close can't follow storage's yes.
        size.zero? ? close_quietly(body, io) : RequestBody::Prefixed.new(head, io)
      end

      def first_chunk(body, io, size)
        head = io.read(size.zero? ? 1 : [ size, RequestBody::Prefixed::CHUNK ].min).to_s.b
        raise UsageError.new("The upload's source is empty when opened again, though it had #{size} bytes " \
          "when hashed; nothing was sent", hint: CHANGED_HINT) if head.empty? && size.positive?
        raise UsageError.new("The upload's source has bytes when opened again, though it was empty when " \
          "hashed; nothing was sent", hint: CHANGED_HINT) if !head.empty? && size.zero?

        head
      rescue IOError, SystemCallError
        # Most often an opener that hands back the reader the hash pass
        # already read and closed.
        close_quietly(body, io)
        raise UsageError.new("The upload's source can't be read when opened again; nothing was sent",
          hint: "Open the source anew on every call, rather than returning the same reader.")
      rescue StandardError
        close_quietly(body, io)
        raise
      end

      CHANGED_HINT = "Start a new upload once the file stops changing."
      private_constant :CHANGED_HINT

      # Closes a probe opening the PUT won't send: a failing close must not
      # replace the error on the way out, or fail an upload storage accepted.
      def close_quietly(body, io)
        io.close if body.close_after_send? && io.respond_to?(:close)
        nil
      rescue StandardError
        nil
      end

      def upload_body(source, byte_size)
        raise UsageError.new("upload byte_size must be a non-negative Integer") \
          unless byte_size.nil? || (byte_size.is_a?(Integer) && byte_size >= 0)

        body, default_filename = \
          case source
          when RequestBody
            [ source, source.path && File.basename(source.path) ]
          when String
            [ RequestBody.bytes(source), nil ]
          when Pathname
            [ RequestBody.file(source), source.basename.to_s ]
          when File
            [ RequestBody.coerce(source), File.basename(source.path) ]
          else
            raise UsageError.new("upload source must be a String, a Pathname, an IO or a Fizzy::RequestBody") \
              unless source.respond_to?(:read)

            [ RequestBody.coerce(source), nil ]
          end

        raise UsageError.new("upload source is a stream that can be read only once",
          hint: "The create needs the file's checksum before its bytes are sent, so the source is read twice: " \
                "pass a Pathname, a String, an IO that can seek, or a Fizzy::RequestBody.stream factory.") \
          unless body.rereadable?

        raise UsageError.new("upload byte_size #{byte_size} disagrees with the source's #{body.length} bytes",
          hint: "Omit byte_size: for a String, a file or a sized RequestBody.") \
          if byte_size && body.length && byte_size != body.length

        raise UsageError.new("upload needs byte_size for a stream of unknown length",
          hint: "Pass byte_size: with the stream's exact length in bytes.") if byte_size.nil? && body.length.nil?

        [ body, default_filename ]
      end

      # The body's length and Content-MD5, from one pass over its bytes before
      # the create. The pass reports no progress, and its count must match
      # the length the caller or the source declared (upload_body refused a
      # source with neither).
      def measure(body, byte_size)
        declared = byte_size || body.length
        if body.bytes?
          [ body.length, ContentMD5.of(body.data) ]
        else
          io = body.open
          checksum, counted = begin
            ContentMD5.of_io(io)
          ensure
            io.close if body.close_after_send? && io.respond_to?(:close)
          end
          raise UsageError.new("upload source yielded #{counted} bytes, not the #{declared} it declared",
            hint: "Pass byte_size: with the stream's exact length in bytes.") if declared != counted

          [ counted, checksum ]
        end
      end

      # The create's answer, checked before any PUT: the URL and the headers
      # to send it with.
      def direct_upload_target(created)
        raise APIError.new("CreateDirectUpload answered something other than an object") unless created.is_a?(Hash)

        %w[signed_id attachable_sgid].each do |field|
          value = created[field]
          raise APIError.new("CreateDirectUpload answered no #{field}") unless value.is_a?(String) && !value.empty?
        end

        target = created["direct_upload"]
        url = target.is_a?(Hash) ? target["url"] : nil
        raise APIError.new("CreateDirectUpload answered no direct_upload.url") unless url.is_a?(String) && !url.empty?

        [ storage_url!(url), storage_headers!(target["headers"]) ]
      end

      # direct_upload.url, refused unless it is absolute http(s), carries no
      # userinfo, and is https, or plain http where the client's base-URL
      # policy allows plain http (localhost or a listed development host;
      # {Http#permits_cleartext?}). No message names more than its origin:
      # the path and query sign it.
      def storage_url!(url)
        uri = begin
          URI.parse(url)
        rescue URI::InvalidURIError
          nil
        end
        problem = if !uri.is_a?(URI::HTTP) || uri.host.nil? || uri.host.empty? || !(1..65_535).cover?(uri.port)
          "is not an absolute http(s) URL"
        elsif uri.userinfo
          "carries credentials of its own"
        elsif uri.scheme.casecmp?("http") && !http.permits_cleartext?(url)
          "is plain HTTP off localhost and the client's development_http_hosts, " \
            "which would send the file and the URL's signature in the clear"
        end
        raise UsageError.new("CreateDirectUpload answered a direct_upload.url that #{problem} " \
          "(#{Security.origin(url)}); nothing was sent to it") if problem

        url
      end

      # direct_upload.headers as given, each a header name and a value that
      # can be sent; absent is none.
      def storage_headers!(headers)
        headers = {} if headers.nil?
        usable = headers.is_a?(Hash) && headers.all? do |name, value|
          name.is_a?(String) && name.b.match?(RequestOptions::TOKEN) && value.is_a?(String) && \
            !value.b.match?(/[\r\n\0]/n)
        end
        raise APIError.new("CreateDirectUpload answered direct_upload.headers that cannot be sent") unless usable

        headers
      end

      def content_type_for(filename)
        CONTENT_TYPES.fetch(File.extname(filename).downcase, DEFAULT_CONTENT_TYPE)
      end

      DOWNLOAD_URL_SHAPE = "download URL must be a path or an absolute http or https URL"
      private_constant :DOWNLOAD_URL_SHAPE

      # The URL hop 1 requests: +url+'s path and query, as written, on the base
      # URL's origin.
      def download_target(url)
        raise UsageError.new("download URL is required") if url.nil? || url.to_s.empty?

        raw = url.to_s
        raise UsageError.new(DOWNLOAD_URL_SHAPE) if raw.start_with?("//")

        uri = begin
          URI.parse(raw)
        rescue URI::InvalidURIError
          nil
        end
        raise UsageError.new("download URL does not parse") if uri.nil?

        absolute = uri.is_a?(URI::HTTP) && uri.host && !uri.host.empty?
        path = uri.scheme.nil? && uri.host.nil? && uri.path.start_with?("/")
        raise UsageError.new(DOWNLOAD_URL_SHAPE) unless absolute || path

        query = uri.query ? "?#{uri.query}" : ""
        "#{Security.origin(http.base_url)}#{uri.path.empty? ? "/" : uri.path}#{query}"
      end

      # The last non-empty segment of the URL's path as sent, percent-decoded once, or
      # "download" when there is none or it would name a directory: empty, ".",
      # "..", or holding a slash or backslash once decoded.
      def download_filename(target)
        segment = URI.parse(target).path.to_s.split("/").reject(&:empty?).last.to_s
        name = decoded_segment(segment)
        name.empty? || name == "." || name == ".." || name.match?(%r{[/\\]}) ? "download" : name
      rescue URI::InvalidURIError
        "download"
      end

      # segment percent-decoded, or as it is when it doesn't decode to UTF-8.
      def decoded_segment(segment)
        decoded = URI.decode_uri_component(segment)
        decoded.valid_encoding? ? decoded : segment
      rescue ArgumentError
        segment
      end

      # The answer's Content-Length, nil when it names none or is content-
      # encoded (Net::HTTP decodes gzip and deflate as it reads, so the
      # header counts other bytes than the body yields).
      def download_length(headers)
        encoding = headers["Content-Encoding"].to_s.strip
        length = headers["Content-Length"].to_s
        encoded = !encoding.empty? && !encoding.casecmp?("identity")
        !encoded && length.match?(/\A\d+\z/) ? length.to_i : nil
      end

      # Hop 1's redirect target, resolved against +target+, or why it isn't
      # followed: an {AuthError} for Fizzy's sign-in on the API origin, else
      # an {APIError} carrying the status and naming none of the Location.
      def download_location(target, answer)
        status = answer.status
        location = answer.headers["Location"].to_s
        resolved = location.empty? ? nil : resolve_location(target, location)
        uri = resolved && URI.parse(resolved)
        problem = if location.empty?
          "has no Location"
        elsif uri.nil?
          "names a Location that does not parse"
        elsif uri.userinfo
          "names a Location carrying a username or password"
        elsif sign_in?(uri, resolved)
          :sign_in
        elsif !(uri.is_a?(URI::HTTP) && uri.host && !uri.host.empty?) || \
            (uri.scheme.casecmp?("http") && !http.permits_cleartext?(resolved))
          "does not name an https URL"
        end
        raise sign_in_error(status, answer.headers), cause: nil if problem == :sign_in
        raise download_refusal(status, answer.headers, problem), cause: nil if problem

        resolved
      end

      # +location+ resolved against +target+, its fragment dropped; nil when
      # it does not parse.
      def resolve_location(target, location)
        uri = URI.parse(target).merge(URI.parse(location))
        uri.fragment = nil
        uri.to_s
      rescue URI::Error
        nil
      end

      # Fizzy's sign-in (/session, /session/new, /session/menu, ...) on the API
      # origin: how it answers a request it can't authenticate.
      def sign_in?(uri, resolved)
        Security.same_origin?(resolved, http.base_url) && (uri.path == "/session" || uri.path.start_with?("/session/"))
      end

      def sign_in_error(status, headers)
        with_request_id(AuthError.new("Authentication failed", http_status: status,
          hint: "Fizzy redirected the download to sign in: the session has expired or the credential isn't accepted"),
          headers)
      end

      def download_refusal(status, headers, problem)
        with_request_id(APIError.new("The download's redirect (HTTP #{status}) #{problem}; not followed",
          http_status: status), headers)
      end

      def with_request_id(error, headers)
        request_id = headers["X-Request-Id"]
        error.instance_variable_set(:@request_id, request_id) if request_id
        error
      end
    end
  end
end
