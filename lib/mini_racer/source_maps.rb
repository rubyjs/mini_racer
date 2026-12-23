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

      # Only inspect the last non-blank line. Matching several MB of base64
      # with a regexp costs considerably more than decoding the map itself.
      INLINE =
        %r{\G[ \t]*//[#@][ \t]*sourceMappingURL=(?i:data:application/json(?:;charset=[\w-]+)?;base64,)}
      FRAME_PREFIX = "JavaScript at "
      ASYNC_PREFIX = "async "
      LOCATION = /:(\d{1,10}):(\d{1,10})(\)?)\z/
      MAX_LOCATION_LEN = 23 # ":9999999999:9999999999)"

      def initialize
        @files = {}
      end

      def clear
        @files.clear
      end

      def register(filename, source)
        name = normalize_filename(filename)
        unless source.encoding.ascii_compatible?
          @files.delete(name)
          return source
        end

        bytes = source.b
        has_suffix = bytes.end_with?(LOAD_SUFFIX)
        limit = has_suffix ? -LOAD_SUFFIX.bytesize - 1 : -1
        last = bytes.rindex(/[^ \t\r\n]/, limit)
        unless last
          @files.delete(name)
          return source
        end

        start = (bytes.rindex("\n", last) || -1) + 1
        header = INLINE.match(bytes, start)
        encoded = bytes.byteslice(header.end(0)..last) if header
        unless encoded && !encoded.empty? &&
                 encoded.count("^A-Za-z0-9+/=").zero?
          @files.delete(name)
          return source
        end

        @files[name] = cache_key(encoded)
        # Don't leave a second copy of the map in each isolate's script source.
        if has_suffix
          source.byteslice(0, start) + source.byteslice((last + 1)..)
        else
          source.byteslice(0, start)
        end
      end

      def resolve(frame)
        if @files.empty? || !frame.start_with?(FRAME_PREFIX) ||
             !frame.valid_encoding?
          return frame
        end

        pos = [frame.length - MAX_LOCATION_LEN, FRAME_PREFIX.length].max
        match = LOCATION.match(frame, pos)
        return frame unless match

        loc = match.begin(0)
        key, name_start = find_file(frame, loc, !match[3].empty?)
        return frame unless key

        map = LOCK.synchronize { CACHE[key] }
        return frame unless map

        location = map.lookup(match[1].to_i - 1, match[2].to_i - 1)
        location ? "#{frame[0, name_start]}#{location}#{match[3]}" : frame
      end

      private

      # Match add_string in the adapter: only Latin-1 and UTF-16LE are
      # special; V8 interprets all other filenames as UTF-8 bytes.
      def normalize_filename(filename)
        name = filename.instance_of?(String) ? filename : String.new(filename)
        return name if name.encoding == Encoding::UTF_8 || name.ascii_only?

        case name.encoding
        when Encoding::ISO_8859_1, Encoding::UTF_16LE
          name.encode(Encoding::UTF_8, invalid: :replace)
        else
          name.dup.force_encoding(Encoding::UTF_8)
        end
      end

      def find_file(frame, loc, wrapped)
        start = FRAME_PREFIX.length
        if wrapped
          open = frame.index(" (", start)
          return unless open
          start = open + 2
        end
        file = frame[start...loc]
        key = @files[file]
        return key, start if key

        if wrapped && file.include?(" (")
          # Both function names and filenames can contain parentheses. Match
          # the longest registered suffix without slicing at every delimiter.
          name =
            @files
              .each_key
              .select { |f| file.end_with?(" (#{f}") }
              .max_by(&:length)
          return @files[name], loc - name.length if name
        elsif !wrapped && file.start_with?(ASYNC_PREFIX)
          return [
            @files[file.delete_prefix(ASYNC_PREFIX)],
            start + ASYNC_PREFIX.length
          ]
        end
        nil
      end

      def cache_key(encoded)
        key = Digest::SHA256.digest(encoded)
        LOCK.synchronize do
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
          @lock.synchronize do
            parse if @encoded
            return unless @checkpoints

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
          encoded = @encoded
          @encoded = nil
          data = JSON.parse(encoded.unpack1("m0"))
          unless data.is_a?(Hash) && data["version"] == 3 &&
                   data["sources"].is_a?(Array) &&
                   data["mappings"].is_a?(String)
            return
          end

          @sources = data["sources"]
          root = data["sourceRoot"]
          if root.is_a?(String) && !root.empty? && root.valid_encoding?
            @root = "#{root.delete_suffix("/")}/"
          end
          @checkpoints = [Cursor.new(data["mappings"])]
          @recent = {}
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
