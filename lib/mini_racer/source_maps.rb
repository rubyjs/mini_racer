# frozen_string_literal: true

require "digest/sha2"
require "json"

module MiniRacer
  class Context
    # Filenames are local to the context. Only the map data is shared, and only
    # while at least one context holds the canonical key for that map.
    class SourceMaps
      CACHE = ObjectSpace::WeakKeyMap.new
      LOCK = Mutex.new

      # Only inspect the last non-blank lines. Matching several MB of base64
      # with a regexp costs considerably more than decoding the map itself.
      INLINE =
        %r{\G[ \t]*//[#@][ \t]*sourceMappingURL=(?i:data:application/json(?:;charset=[\w-]+)?;base64,)}
      # Match V8's Scanner::TryToParseMagicComment: exactly one whitespace char
      # after //[#@], then sourceURL=, optional whitespace, non-whitespace value,
      # and trailing horizontal whitespace only (trailing non-whitespace clears it).
      SOURCE_URL = %r{\G[ \t]*//[#@][ \t]sourceURL=[ \t]*(\S*)([^\r\n]*)}
      TRAILING_WS = /\A[ \t\f\v]*\z/
      FRAME_PREFIX = "JavaScript at "
      ASYNC_PREFIX = "async "
      LOCATION = /:(\d{1,10}):(\d{1,10})(\)?)\z/
      MAX_LOCATION_LEN = 23 # ":9999999999:9999999999)"

      class Snapshot
        EMPTY = {}.freeze
        private_constant :EMPTY

        def initialize(files)
          @files = files
          @leases = 0
          @detached = false
        end

        def lease
          @leases += 1
          self
        end

        def leased?
          @leases > 0
        end

        def detach!
          @detached = true
          clear_files if @leases.zero?
          nil
        end

        def release
          @leases -= 1 if @leases > 0
          clear_files if @detached && @leases.zero?
          nil
        end

        def resolve(frame)
          SourceMaps.resolve_with(@files, frame)
        end

        private

        def clear_files
          @files.clear unless @files.frozen?
          @files = EMPTY
        end
      end

      def initialize
        @files = {}
        @snapshot = nil
      end

      def clear
        if @snapshot&.leased?
          # Replace without mutating so any in-flight Snapshot keeps its entries
          # until its last lease is released.
          @snapshot.detach!
          @files = {}
        else
          # Clear in place when nothing is leased so a stale C-stack reference
          # to the cached Snapshot or hash cannot keep map keys alive.
          @snapshot&.detach!
          @files.clear
        end
        @snapshot = nil
        nil
      end

      def prepare(filename, source)
        name = filename ? normalize_filename(filename) : nil
        return source, name, nil unless source.encoding.ascii_compatible?

        bytes = source.b
        has_suffix = bytes.end_with?(LOAD_SUFFIX)
        limit =
          (
            has_suffix ? bytes.bytesize - LOAD_SUFFIX.bytesize : bytes.bytesize
          ) - 1
        return source, name, nil if limit < 0

        last = bytes.rindex(/[^ \t\r\n]/, limit)
        return source, name, nil unless last

        start = (bytes.rindex("\n", last) || -1) + 1
        source_url = nil
        seen_source_url = false
        skipped_source_url = false
        while (url_match = SOURCE_URL.match(bytes, start))
          skipped_source_url = true
          unless seen_source_url
            seen_source_url = true
            source_url = extract_source_url(source, url_match)
          end
          if start < 2
            last = nil
            break
          end
          last = bytes.rindex(/[^ \t\r\n]/, start - 2)
          break unless last
          start = (bytes.rindex("\n", last) || -1) + 1
        end

        if last && (header = INLINE.match(bytes, start))
          encoded = bytes.byteslice(header.end(0)..last)
        end

        # Also recognize `//# sourceURL=` placed directly above `//# sourceMappingURL=`.
        if encoded && !seen_source_url && start >= 2
          prev_last = bytes.rindex(/[^ \t\r\n]/, start - 2)
          if prev_last
            prev_start = (bytes.rindex("\n", prev_last) || -1) + 1
            if (url_match = SOURCE_URL.match(bytes, prev_start))
              source_url = extract_source_url(source, url_match)
            end
          end
        end

        effective_name = source_url || name
        return source, nil, nil unless effective_name
        unless encoded && !encoded.empty? &&
                 encoded.count("^A-Za-z0-9+/=").zero?
          return source, effective_name, nil
        end

        key = cache_key(encoded)
        # Don't leave a second copy of the map in each isolate's script source.
        stripped =
          if has_suffix || skipped_source_url
            source.byteslice(0, start) + source.byteslice((last + 1)..)
          else
            source.byteslice(0, start)
          end
        [stripped, effective_name, key]
      end

      def commit(name, key)
        return nil unless name

        if key
          return nil if @files[name].equal?(key)
          detach_files if @snapshot&.leased?
          @files[name] = key
        else
          return nil unless @files.key?(name)
          detach_files if @snapshot&.leased?
          @files.delete(name)
          if @files.empty?
            @snapshot&.detach!
            @snapshot = nil
          end
        end
        nil
      end

      def register(filename, source)
        stripped, name, key = prepare(filename, source)
        commit(name, key)
        stripped
      end

      def snapshot(own_name = nil, own_key = nil)
        if own_name && !@files[own_name].equal?(own_key)
          files = @files.dup
          if own_key
            files[own_name] = own_key
          else
            files.delete(own_name)
          end
          return nil if files.empty?

          snap = Snapshot.new(files)
          snap.lease
          snap.detach!
          return snap
        end
        return nil if @files.empty?

        (@snapshot ||= Snapshot.new(@files)).lease
      end

      def release_snapshot(snap)
        snap&.release
        nil
      end

      def resolve(frame)
        SourceMaps.resolve_with(@files, frame)
      end

      def self.with_lock(mutex)
        return yield false if mutex.owned?

        entered = false
        begin
          mutex.synchronize do
            entered = true
            return yield true
          end
        rescue ThreadError
          raise if entered
        end

        locked = false
        begin
          Thread.handle_interrupt(Object => :never) { locked = mutex.try_lock }
          yield locked
        ensure
          Thread.handle_interrupt(Object => :never) { mutex.unlock if locked }
        end
      end

      def self.resolve_with(files, frame)
        if files.empty? || !frame.start_with?(FRAME_PREFIX) ||
             !frame.valid_encoding?
          return frame
        end

        pos = [frame.length - MAX_LOCATION_LEN, FRAME_PREFIX.length].max
        match = LOCATION.match(frame, pos)
        return frame unless match

        loc = match.begin(0)
        key, name_start = find_file(files, frame, loc, !match[3].empty?)
        return frame unless key

        map =
          if key.is_a?(Map)
            key
          else
            with_lock(LOCK) { |locked| CACHE[key] if locked }
          end
        return frame unless map

        location = map.lookup(match[1].to_i - 1, match[2].to_i - 1)
        location ? "#{frame[0, name_start]}#{location}#{match[3]}" : frame
      end

      def self.find_file(files, frame, loc, wrapped)
        start = FRAME_PREFIX.length
        if wrapped
          open = frame.index(" (", start)
          return unless open
          start = open + 2
        end
        file = frame[start...loc]
        key = files[file]
        return key, start if key

        if wrapped && file.include?(" (")
          # Both function names and filenames can contain parentheses. Match
          # the longest registered suffix without slicing at every delimiter.
          name =
            files
              .each_key
              .select { |f| file.end_with?(" (#{f}") }
              .max_by(&:length)
          return files[name], loc - name.length if name
        elsif !wrapped && file.start_with?(ASYNC_PREFIX)
          return [
            files[file.delete_prefix(ASYNC_PREFIX)],
            start + ASYNC_PREFIX.length
          ]
        end
        nil
      end
      private_class_method :find_file

      private

      def detach_files
        @snapshot&.detach!
        @files = @files.dup
        @snapshot = nil
      end

      def extract_source_url(source, url_match)
        url = url_match[1]
        return nil if url.empty? || !TRAILING_WS.match?(url_match[2])

        normalize_filename(source.byteslice(url_match.begin(1), url.bytesize))
      end

      # Match add_string in the adapter: ASCII-8BIT/UTF-8/US-ASCII are sent as
      # UTF-8 bytes; ISO-8859-1, UTF-16LE, and other encodings are transcoded
      # to UTF-8.
      def normalize_filename(filename)
        name = filename.instance_of?(String) ? filename : String.new(filename)
        if name.encoding == Encoding::UTF_8 || name.ascii_only?
          return name.frozen? ? name : name.dup.freeze
        end

        case name.encoding
        when Encoding::ASCII_8BIT, Encoding::US_ASCII
          name.dup.force_encoding(Encoding::UTF_8).freeze
        else
          name.encode(
            Encoding::UTF_8,
            invalid: :replace,
            undef: :replace
          ).freeze
        end
      end

      def cache_key(encoded)
        key = Digest::SHA256.digest(encoded)
        SourceMaps.with_lock(LOCK) do |locked|
          return Map.new(encoded) unless locked
          existing = CACHE.getkey(key)
          return existing if existing
          CACHE[key] = Map.new(encoded)
          key
        end
      end

      class Map
        ABSOLUTE_SOURCE = %r{\A(?:/|[A-Za-z][A-Za-z0-9+.-]*:)}
        RECENT_LIMIT = 128

        def initialize(encoded)
          # A substring can keep the whole JS bundle alive.
          @encoded = String.new(capacity: encoded.bytesize) << encoded
          @lock = Mutex.new
        end

        def lookup(line, column)
          return if line.negative? || column.negative?
          SourceMaps.with_lock(@lock) do |locked|
            next unless locked
            parse if @encoded
            next unless @checkpoints

            @recent.fetch([line, column]) do |key|
              result = resolve_position(line, column)
              @recent.shift if @recent.size >= RECENT_LIMIT
              @recent[key] = result
            end
          rescue JSON::ParserError, ArgumentError, EncodingError
            # Never mask the JS exception, or retry a broken map on every throw.
            @encoded = @checkpoints = @sources = @root = @recent = nil
          end
        end

        private

        def parse
          data = JSON.parse(@encoded.unpack1("m0"))
          unless data.is_a?(Hash) && data["version"] == 3 &&
                   data["sources"].is_a?(Array) &&
                   data["mappings"].is_a?(String)
            @encoded = nil
            return
          end

          sources = data["sources"]
          root = data["sourceRoot"]
          if root.is_a?(String) && !root.empty? && root.valid_encoding?
            root = "#{root.delete_suffix("/")}/"
          else
            root = nil
          end
          checkpoints = [Cursor.new(data["mappings"])]
          recent = {}

          @sources = sources
          @root = root
          @checkpoints = checkpoints
          @recent = recent
          @encoded = nil
        end

        def resolve_position(line, column)
          index = @checkpoints.bsearch_index { |c| c.past?(line, column) }
          cursor = @checkpoints[(index || @checkpoints.size) - 1].dup
          position =
            cursor.seek(line, column) do
              @checkpoints << cursor.dup unless index
            end
          return unless position

          file, row, col = position
          source = @sources[file]
          unless source.is_a?(String) && !source.empty? &&
                   source.valid_encoding?
            return
          end
          source = "#{@root}#{source}" if @root &&
            !ABSOLUTE_SOURCE.match?(source)
          "#{source}:#{row + 1}:#{col + 1}"
        end
      end

      # Source map v3 segments are delta-encoded across lines. Walk only as far
      # as requested and save sparse restart points, even within minified lines.
      class Cursor
        STRIDE = 1024 # bytes between restart points
        COMMA = ",".ord
        SEMICOLON = ";".ord
        DIGITS = Array.new(256)
        SINGLE = Array.new(256)
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
          .each_byte
          .with_index do |byte, i|
          DIGITS[byte] = i
          SINGLE[byte] = i.odd? ? -(i >> 1) : i >> 1 if i < 32
        end
        DIGITS.freeze
        SINGLE.freeze

        def initialize(mappings)
          @mappings = mappings
          @offset = @line = @column = 0
          @source = @row = @col = 0
          @mapped = false
        end

        def past?(line, column)
          @line > line || (@line == line && @column > column)
        end

        def seek(target_line, target_col)
          mappings = @mappings
          single = SINGLE
          checkpoint = @offset + STRIDE
          while (byte = mappings.getbyte(@offset))
            if @offset >= checkpoint
              yield
              checkpoint = @offset + STRIDE
            end

            if byte == SEMICOLON
              break if @line == target_line
              # A new line resets the generated column, not the original position.
              @offset += 1
              @line += 1
              @column = 0
              @mapped = false
              next
            end

            @offset += 1
            delta = single[byte] || vlq_multi(byte)
            raise ArgumentError if delta.negative?
            break if @line == target_line && @column + delta > target_col
            @column += delta

            byte = mappings.getbyte(@offset)
            # A one-field segment starts an unmapped range.
            @mapped = byte && byte != COMMA && byte != SEMICOLON
            if @mapped
              @offset += 1
              @source += single[byte] || vlq_multi(byte)
              byte = mappings.getbyte(@offset)
              @offset += 1
              @row += (byte && single[byte]) || vlq_multi(byte)
              byte = mappings.getbyte(@offset)
              @offset += 1
              @col += (byte && single[byte]) || vlq_multi(byte)
              raise ArgumentError if (@source | @row | @col).negative?

              # Consume the optional name but keep the function name from V8.
              byte = mappings.getbyte(@offset)
              if byte && byte != COMMA && byte != SEMICOLON
                @offset += 1
                vlq_multi(byte) unless single[byte]
                byte = mappings.getbyte(@offset)
                if byte && byte != COMMA && byte != SEMICOLON
                  raise ArgumentError
                end
              end
            end
            @offset += 1 if byte == COMMA
          end
          [@source, @row, @col] if @mapped && @line == target_line
        end

        private

        # Most deltas fit in a single base64 digit. Only loop for larger
        # values, rejecting truncated encodings and values wider than 32 bits.
        def vlq_multi(byte)
          digit = byte && DIGITS[byte]
          raise ArgumentError unless digit
          value = digit & 31
          shift = 5
          while (byte = @mappings.getbyte(@offset))
            digit = DIGITS[byte]
            raise ArgumentError unless digit && (shift < 30 || digit < 4)
            @offset += 1
            value |= (digit & 31) << shift
            return value.odd? ? -(value >> 1) : value >> 1 if digit < 32
            shift += 5
          end
          raise ArgumentError # truncated segment
        end
      end
    end
  end
end
