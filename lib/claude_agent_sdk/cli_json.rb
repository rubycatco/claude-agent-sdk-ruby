# frozen_string_literal: true

require 'json'
require_relative 'errors'

module ClaudeAgentSDK
  # Parses the JSON that the CLI writes to stdout.
  #
  # The CLI is a Node.js program. A JavaScript string can hold half of a
  # surrogate pair (text cut in the middle of an emoji), and JSON.stringify
  # writes it as a lone escape such as `\ud83d`. Ruby's parser rejects a lone
  # first half, and json 2.x turns a lone second half into a String that is not
  # valid UTF-8, which JSON.generate then refuses. Python's parser accepts both.
  # Here each half becomes U+FFFD, which is also what the CLI writes in its
  # place in the transcript.
  #
  # Two keys of one object can become the same key that way. Keeping one of them
  # would show a permission callback less than the tool is asked to do, so such a
  # document is an error.
  #
  # So is one nested deeper than JSON.parse goes (100 levels). Its NestingError is
  # a ParserError, which a reader takes for an unfinished line, and the CLI would
  # wait for its answer for ever.
  #
  # @api private
  module CLIJSON
    SURROGATE = /\\u[dD][89a-fA-F]/
    # Matches every escape, so that in `\\ud83d` (an escaped backslash, then
    # plain letters) the second backslash is not taken for the start of one.
    ESCAPE = /\\(?:u[dD][89abAB]\h\h\\u[dD][c-fC-F]\h\h|(?<half>u[dD][89a-fA-F]\h\h)|.)/
    # Matches every string, so that a quote inside one is not taken for the start
    # of the next. The group is there when the string is a key.
    STRING = /"(?>[^"\\]+|\\.)*+"\s*(:)?/m
    private_constant :SURROGATE, :ESCAPE, :STRING

    # @param text [String] one JSON document, UTF-8 whatever its encoding tag;
    #   the keywords go to JSON.parse
    # @raise [JSON::ParserError] when it is not valid JSON
    # @raise [CLIJSONDecodeError] when two keys differ only in their halves, or
    #   when it is nested too deep; shows nothing of the text
    def self.parse(text, **)
      bytes = text.b # a regexp raises on a String with invalid bytes
      return JSON.parse(text, **) unless bytes.match?(SURROGATE)

      replaced = bytes.gsub(ESCAPE) { |escape| Regexp.last_match(:half) ? '\ufffd' : escape }
      return JSON.parse(text, **) if replaced == bytes

      # Without the option json 3.x refuses a repeated key as text that is not
      # JSON, and json 2.x prints the key in a warning. JSON.stringify never
      # repeats one, so a missing pair is a key that became the same as another.
      data = JSON.parse(replaced.dup.force_encoding(Encoding::UTF_8), **, allow_duplicate_key: true)
      return data if count_pairs(data) == replaced.scan(STRING).count { |(colon)| colon }

      raise CLIJSONDecodeError.new(
        'two keys of an object differ only in a lone surrogate (half an emoji)',
        StandardError.new("A message of #{bytes.bytesize} bytes cannot be read without losing one of them")
      )
    rescue JSON::NestingError => e # "nesting of 101 is too deep"
      raise CLIJSONDecodeError.new('the message is nested too deep', e)
    end

    def self.count_pairs(data)
      case data
      when Hash then data.size + data.each_value.sum { |value| count_pairs(value) }
      when Array then data.sum { |value| count_pairs(value) }
      else 0
      end
    end
    private_class_method :count_pairs
  end
end
