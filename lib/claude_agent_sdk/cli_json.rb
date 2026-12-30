# frozen_string_literal: true

require 'json'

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
  # @api private
  module CLIJSON
    SURROGATE = /\\u[dD][89a-fA-F]/
    # Matches every escape, so that in `\\ud83d` (an escaped backslash, then
    # plain letters) the second backslash is not taken for the start of one.
    ESCAPE = /\\(?:u[dD][89abAB]\h\h\\u[dD][c-fC-F]\h\h|(?<half>u[dD][89a-fA-F]\h\h)|.)/
    private_constant :SURROGATE, :ESCAPE

    # @param text [String] one JSON document, UTF-8 whatever its encoding tag;
    #   the keywords go to JSON.parse
    # @raise [JSON::ParserError] when it is not valid JSON
    def self.parse(text, **)
      bytes = text.b # a regexp raises on a String with invalid bytes
      return JSON.parse(text, **) unless bytes.match?(SURROGATE)

      bytes.gsub!(ESCAPE) { |escape| Regexp.last_match(:half) ? '\ufffd' : escape }
      JSON.parse(bytes.force_encoding(Encoding::UTF_8), **)
    end
  end
end
