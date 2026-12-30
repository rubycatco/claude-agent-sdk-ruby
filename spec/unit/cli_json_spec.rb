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

  it 'raises JSON::ParserError for text that is not JSON' do
    ['{"text":"\ud83d"', '{"text":', "\xFF"].each do |text|
      expect { described_class.parse(text) }.to raise_error(JSON::ParserError)
    end
  end
end
