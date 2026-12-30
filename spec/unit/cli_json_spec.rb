# frozen_string_literal: true

require 'spec_helper'

RSpec.describe ClaudeAgentSDK::CLIJSON do
  def parse(escaped)
    described_class.parse(%({"text":"#{escaped}"})).fetch('text')
  end

  {
    '\ud83d' => "\uFFFD", '\uDE00' => "\uFFFD", 'a\ud83dz' => "a\uFFFDz",
    '\ud83d\ud83d\ude00' => "\uFFFD\u{1F600}", '\ude00\ud83d' => "\uFFFD\uFFFD", '\ud83d\n\ude00' => "\uFFFD\n\uFFFD",
    '\ud83d\u0041' => "\uFFFDA", '\uD83d' => "\uFFFD", '\uD83D\uDe00' => "\u{1F600}"
  }.each do |escaped, text|
    it "reads each lone surrogate of #{escaped} as U+FFFD" do
      expect(parse(escaped)).to eq(text)
    end
  end

  {
    '\ud83d\ude00' => "\u{1F600}", "\u{1F600}" => "\u{1F600}", '\u20ac\ud7ff\ue000' => "\u20AC\uD7FF\uE000",
    '\\\\ud83d' => '\ud83d', '\\\\\\\\ude00 \ud83d' => "\\\\ude00 \uFFFD", '\\\\\ud83d' => "\\\uFFFD"
  }.each do |escaped, text|
    it "leaves whole pairs, other escapes and escaped backslashes alone in #{escaped}" do
      expect(parse(escaped)).to eq(text)
    end
  end

  it 'reads bytes as UTF-8, passes options on and does not change its argument' do
    line = %({"text":"5 \u20AC \\ud83d"}).b.freeze

    expect(described_class.parse(line, symbolize_names: true)).to eq(text: "5 \u20AC \uFFFD")
    expect(described_class.parse(line)['text'].encoding).to eq(Encoding::UTF_8)
  end

  # With /i on the patterns these were read as halves, so malformed text passed.
  ['\UD83D', '\ud83d-\UDE00', '\ud83d\UDE00', '\UD83D\ude00'].each do |escaped|
    it "still refuses the uppercase U in #{escaped}" do
      expect { parse(escaped) }.to raise_error(JSON::ParserError)
    end
  end

  describe 'a lone surrogate in a key' do
    it 'becomes U+FFFD when the key stays different from the others' do
      text = '{"\ud83d":{"\ud83d":1,"\ud83dx":[{"\ude00":2}]},"":3,"a\\"\ud83d":4}'

      expect(described_class.parse(text))
        .to eq("\uFFFD" => { "\uFFFD" => 1, "\uFFFDx" => [{ "\uFFFD" => 2 }] }, '' => 3, "a\"\uFFFD" => 4)
    end

    {
      'the character itself' => %({"\\ud83d":"SECRET","\uFFFD":"b"}), 'another half' => '{"\ud83d":"SECRET","\ud83e":"b"}',
      'a key of a nested object' => '[{"a":{"\ud83dKEY":"SECRET","\ude00KEY" : "b"}}]'
    }.each do |which, text|
      [{}, { symbolize_names: true }].each do |options|
        it "is an error that shows no input when it becomes the same as #{which} (#{options})" do
          error = nil
          expect do
            described_class.parse(text, **options)
          rescue ClaudeAgentSDK::CLIJSONDecodeError => e
            error = e
          end.not_to output.to_stderr

          expect(error&.message).to include('two keys')
          expect([error.message, error.line, error.original_error.message].join).not_to match(/SECRET|KEY/)
        end
      end
    end

    it 'does not take a value for a key' do
      text = '{"a":["\ud83d",":",":x","\\":","\":"],"b" :"{\"c\":1}"}'

      expect(described_class.parse(text)).to eq('a' => ["\uFFFD", ':', ':x', '":', '":'], 'b' => '{"c":1}')
    end
  end

  # A NestingError is a ParserError, which a reader takes for an unfinished line.
  { 'whole text' => 'KEY', 'text with a lone surrogate' => '\ud83dKEY' }.each do |which, key|
    it "raises an error that is no ParserError and shows no input for #{which} nested too deep" do
      deep = ->(levels) { %({"#{key}":"SECRET","x":#{'[' * (levels - 1)}0#{']' * (levels - 1)}}) }

      expect(described_class.parse(deep.call(100)).size).to eq(2)
      expect { described_class.parse(deep.call(101)) }
        .to raise_error(ClaudeAgentSDK::CLIJSONDecodeError, /nested too deep/) { |error|
          expect([error.full_message, error.line, error.original_error.full_message].join).not_to match(/SECRET|KEY/)
        }
    end
  end

  it 'raises JSON::ParserError for text that is not JSON' do
    ['{"text":"\ud83d"', '{"text":', "\xFF"].each do |text|
      expect { described_class.parse(text) }.to raise_error(JSON::ParserError)
    end
  end
end
