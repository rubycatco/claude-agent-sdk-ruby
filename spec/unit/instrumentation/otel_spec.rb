# frozen_string_literal: true

# Prevent require 'opentelemetry' from trying to load the real gem —
# we define our own mock module below.
$LOADED_FEATURES << 'opentelemetry' unless $LOADED_FEATURES.any? { |f| f.end_with?('/opentelemetry.rb') || f == 'opentelemetry' }

require 'claude_agent_sdk/instrumentation'

# Mock OpenTelemetry classes for testing without the actual gem
module OpenTelemetry
  module Trace
    class Status
      attr_reader :code, :description

      OK = 0
      ERROR = 1

      def self.error(description = '')
        new(ERROR, description)
      end

      def self.ok
        new(OK)
      end

      def initialize(code, description = '')
        @code = code
        @description = description
      end
    end

    def self.current_span
      Context.current[:span]
    end

    def self.context_with_span(span)
      Context.current.merge(span: span)
    end
  end

  module Context
    def self.current
      Thread.current[:mock_otel_context] || {}
    end

    def self.with_current(context)
      previous = Thread.current[:mock_otel_context]
      Thread.current[:mock_otel_context] = context
      yield
    ensure
      Thread.current[:mock_otel_context] = previous
    end
  end

  def self.tracer_provider
    @tracer_provider ||= MockTracerProvider.new
  end

  class MockTracerProvider
    def tracer(name, version = nil)
      MockTracer.new(name, version)
    end
  end

  class MockTracer
    attr_reader :name, :version

    def initialize(name, version)
      @name = name
      @version = version
    end

    def start_span(name, attributes: {})
      MockSpan.new(name, attributes)
    end

    def in_span(name, attributes: {})
      span = start_span(name, attributes: attributes)
      yield span
      span.finish
      span
    end
  end

  class MockSpan
    attr_reader :name, :attributes, :events, :finished, :parent_context
    attr_accessor :status

    def initialize(name, attributes = {})
      @name = name
      @attributes = attributes.dup
      @parent_context = Context.current
      @events = []
      @finished = false
      @status = nil
    end

    def set_attribute(key, value)
      @attributes[key] = value
    end

    def add_attributes(attrs)
      @attributes.merge!(attrs)
    end

    def add_event(name, attributes: {})
      @events << { name: name, attributes: attributes }
    end

    def record_exception(error, attributes: {})
      add_event('exception', attributes: {
        'exception.type' => error.class.name,
        'exception.message' => error.message
      }.merge(attributes))
    end

    def finish
      @finished = true
    end
  end
end

RSpec.describe ClaudeAgentSDK::Instrumentation::OTelObserver do
  let(:observer) { described_class.new }
  let(:tracer) { OpenTelemetry.tracer_provider.tracer('test') }

  # Capture spans created by the observer
  let(:created_spans) { [] }

  before do
    # Track all spans created
    allow_any_instance_of(OpenTelemetry::MockTracer).to receive(:start_span) do |_tracer, name, **kwargs|
      span = OpenTelemetry::MockSpan.new(name, kwargs[:attributes] || {})
      created_spans << span
      span
    end
  end

  describe 'parent context across execution boundaries' do
    let(:transport) { instance_double(ClaudeAgentSDK::SubprocessCLITransport, connect: true, close: nil, write: nil) }
    let(:query_handler) do
      instance_double(ClaudeAgentSDK::Query, start: true, initialize_protocol: nil,
                                             wait_for_result_and_end_input: nil, close: nil)
    end

    before do
      allow(ClaudeAgentSDK::SubprocessCLITransport).to receive(:new).and_return(transport)
      allow(ClaudeAgentSDK::Query).to receive(:new).and_return(query_handler)
      allow(query_handler).to receive(:spawn_task) { |&block| block.call }
      allow(query_handler).to receive(:receive_messages)
        .and_yield(type: 'system', subtype: 'init', session_id: 'context-session', model: 'claude-sonnet-4')
        .and_yield(type: 'result', subtype: 'success', session_id: 'context-session', duration_ms: 1,
                   duration_api_ms: 1, num_turns: 1, is_error: false)
    end

    %i[thread inline].each do |scheduling|
      %i[query client].each do |entrypoint|
        it "preserves each caller's parent and baggage for #{entrypoint} in #{scheduling} mode" do
          # Construct once OUTSIDE the parent scope, then reuse: capturing at
          # observer creation would incorrectly latch a missing/stale parent.
          options = ClaudeAgentSDK::ClaudeAgentOptions.new(observers: [observer], callback_scheduling: scheduling)
          parents = [Object.new, Object.new]
          contexts = parents.map { |parent| { span: parent, baggage: { 'request' => parent.object_id } } }

          Async do
            contexts.each do |context|
              OpenTelemetry::Context.with_current(context) do
                if entrypoint == :query
                  ClaudeAgentSDK.query(prompt: 'hello', options: options, transport: transport) { |_message| nil }
                else
                  client = ClaudeAgentSDK::Client.new(options: options)
                  begin
                    client.connect
                    client.receive_response { |_message| nil }
                  ensure
                    client.disconnect
                  end
                end
                expect(OpenTelemetry::Context.current).to equal(context)
              end
            end
          end.wait

          expect(created_spans.map(&:parent_context)).to eq(contexts)
          expect(created_spans).to all(have_attributes(finished: true))
        end
      end
    end

    it 'preserves the parent when Client.open creates a reactor from synchronous code' do
      options = ClaudeAgentSDK::ClaudeAgentOptions.new(observers: [observer])
      context = { span: Object.new, baggage: { 'request' => 'synchronous' } }
      OpenTelemetry::Context.with_current(context) do
        ClaudeAgentSDK::Client.open(options: options) do |client|
          client.receive_response { |_message| nil }
        end
        expect(OpenTelemetry::Context.current).to equal(context)
      end

      expect(created_spans.map(&:parent_context)).to eq([context])
      expect(created_spans).to all(have_attributes(finished: true))
    end

    it 'restores the destination context when a captured operation raises' do
      source = { span: Object.new, baggage: { 'request' => 'source' } }
      destination = { span: Object.new }
      operation = OpenTelemetry::Context.with_current(source) do
        ClaudeAgentSDK::FiberBoundary.capture_otel_context do
          expect(OpenTelemetry::Context.current).to equal(source)
          raise 'operation failed'
        end
      end

      OpenTelemetry::Context.with_current(destination) do
        expect { operation.call }.to raise_error('operation failed')
        expect(OpenTelemetry::Context.current).to equal(destination)
      end
    end

    it 'does not load OpenTelemetry or wrap operations when it is absent' do
      hide_const('OpenTelemetry')
      operation = proc { :unchanged }
      expect(ClaudeAgentSDK::FiberBoundary.capture_otel_context(&operation)).to equal(operation)

      Async do
        expect(ClaudeAgentSDK::FiberBoundary.invoke { [Fiber.scheduler, :value] }).to eq([nil, :value])
      end.wait
      expect(defined?(OpenTelemetry)).to be_nil
    end
  end

  describe 'parent context in real Query child tasks' do
    %i[thread inline].each do |scheduling|
      %i[query client].each do |entrypoint|
        it "preserves context for streamed prompts and routed callbacks via #{entrypoint} in #{scheduling} mode" do
          incoming = Async::Queue.new
          responses = []
          callback_id = nil
          transport = instance_double(ClaudeAgentSDK::SubprocessCLITransport, connect: true, close: nil)
          allow(ClaudeAgentSDK::SubprocessCLITransport).to receive(:new).and_return(transport)
          allow(transport).to receive(:end_input) { incoming.enqueue(:end) }
          allow(transport).to receive(:read_messages) do |&receive|
            loop do
              message = incoming.dequeue
              break if message == :end

              receive.call(message)
            end
          end
          allow(transport).to receive(:write) do |json|
            message = JSON.parse(json, symbolize_names: true)
            case message[:type]
            when 'control_request'
              callback_id = message.dig(:request, :hooks, :PreToolUse, 0, :hookCallbackIds, 0)
              incoming.enqueue(type: 'control_response',
                               response: { subtype: 'success', request_id: message[:request_id], response: {} })
            when 'user'
              [
                { subtype: 'hook_callback', callback_id: callback_id, input: { hook_event_name: 'PreToolUse' } },
                { subtype: 'can_use_tool', tool_name: 'Read', input: {} },
                { subtype: 'mcp_message', server_name: 'tools',
                  message: { id: 1, method: 'tools/call', params: { name: 'probe', arguments: {} } } }
              ].each_with_index do |request, index|
                incoming.enqueue(type: 'control_request', request_id: "callback_#{index}", request: request)
              end
            when 'control_response'
              responses << message[:response]
              if responses.size == 3
                incoming.enqueue(type: 'result', subtype: 'success', session_id: 'context-session',
                                 duration_ms: 1, duration_api_ms: 1, num_turns: 1, is_error: false)
              end
            end
          end

          seen = {}
          wrapper_contexts = []
          prompt_observer = Object.new.extend(ClaudeAgentSDK::Observer)
          prompt_observer.define_singleton_method(:on_user_prompt) { |_prompt| seen[:prompt] = OpenTelemetry::Context.current }
          hook = lambda do |*_args|
            seen[:hook] = OpenTelemetry::Context.current
            {}
          end
          permission = lambda do |*_args|
            seen[:permission] = OpenTelemetry::Context.current
            ClaudeAgentSDK::PermissionResultAllow.new
          end
          tool = ClaudeAgentSDK.create_tool('probe', 'Probe context', {}) do |_args|
            seen[:tool] = OpenTelemetry::Context.current
            { content: [] }
          end
          options = ClaudeAgentSDK::ClaudeAgentOptions.new(
            observers: [prompt_observer], callback_scheduling: scheduling,
            callback_wrapper: lambda { |invocation|
              wrapper_contexts << OpenTelemetry::Context.current
              invocation.call
            },
            hooks: { PreToolUse: [ClaudeAgentSDK::HookMatcher.new(hooks: [hook])] }, can_use_tool: permission,
            mcp_servers: { tools: ClaudeAgentSDK.create_sdk_mcp_server(name: 'tools', tools: [tool]) }
          )
          prompt = [{ type: 'user', message: { role: 'user', content: 'hello' } }].each
          context = { span: Object.new, baggage: { 'request' => "#{entrypoint}-#{scheduling}" } }

          Async do |task|
            task.with_timeout(2) do
              OpenTelemetry::Context.with_current(context) do
                if entrypoint == :query
                  ClaudeAgentSDK.query(prompt: prompt, options: options, transport: transport) { |_message| nil }
                else
                  ClaudeAgentSDK::Client.open(prompt, options: options) { |client| client.receive_response { |_message| nil } }
                end
                expect(OpenTelemetry::Context.current).to equal(context)
              end
            end
          end.wait

          expect(responses.map { |response| response[:subtype] }).to eq(%w[success success success])
          expect(responses.find { |response| response[:request_id] == 'callback_2' }.dig(:response, :mcp_response, :result, :isError)).to be false
          expect(seen).to eq(prompt: context, hook: context, permission: context, tool: context)
          expect(wrapper_contexts.size).to be >= 4
          expect(wrapper_contexts).to all(eq(context))
        end
      end
    end
  end

  describe '#on_message with InitMessage' do
    let(:init_message) do
      ClaudeAgentSDK::InitMessage.new(
        subtype: 'init',
        data: {},
        uuid: 'uuid-1',
        session_id: 'sess-123',
        model: 'claude-sonnet-4',
        cwd: '/tmp/test',
        claude_code_version: '2.1.0',
        permission_mode: 'default',
        tools: nil, mcp_servers: nil, agents: nil, api_key_source: nil,
        betas: nil, slash_commands: nil, output_style: nil, skills: nil,
        plugins: nil, fast_mode_state: nil
      )
    end

    it 'creates a root span with gen_ai attributes' do
      observer.on_message(init_message)

      expect(created_spans.length).to eq(1)
      span = created_spans.first
      expect(span.name).to eq('claude_agent.session')
      expect(span.attributes['gen_ai.system']).to eq('anthropic')
      expect(span.attributes['gen_ai.request.model']).to eq('claude-sonnet-4')
      expect(span.attributes['session.id']).to eq('sess-123')
    end

    it 'sets OpenInference attributes for Langfuse compatibility' do
      observer.on_message(init_message)

      span = created_spans.first
      expect(span.attributes['openinference.span.kind']).to eq('AGENT')
      expect(span.attributes['llm.model_name']).to eq('claude-sonnet-4')
      expect(span.attributes['input.mime_type']).to eq('text/plain')
      expect(span.attributes['output.mime_type']).to eq('text/plain')
    end

    it 'includes optional metadata attributes' do
      observer.on_message(init_message)

      span = created_spans.first
      expect(span.attributes['claude_code.version']).to eq('2.1.0')
      expect(span.attributes['claude_code.cwd']).to eq('/tmp/test')
      expect(span.attributes['claude_code.permission_mode']).to eq('default')
    end
  end

  describe '#on_message with AssistantMessage' do
    let(:init_message) do
      ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
    end

    let(:assistant_message) do
      ClaudeAgentSDK::AssistantMessage.new(
        content: [
          ClaudeAgentSDK::TextBlock.new(text: 'Hello!'),
          ClaudeAgentSDK::TextBlock.new(text: 'How can I help?')
        ],
        model: 'claude-sonnet-4',
        usage: { input_tokens: 100, output_tokens: 50 }
      )
    end

    before do
      observer.on_message(init_message)
      created_spans.clear
    end

    it 'creates a generation span' do
      observer.on_message(assistant_message)

      generation_spans = created_spans.select { |s| s.name == 'claude_agent.generation' }
      expect(generation_spans.length).to eq(1)

      span = generation_spans.first
      expect(span.attributes['gen_ai.response.model']).to eq('claude-sonnet-4')
      expect(span.attributes['gen_ai.usage.input_tokens']).to eq(100)
      expect(span.attributes['gen_ai.usage.output_tokens']).to eq(50)
      expect(span.attributes['gen_ai.completion']).to eq("Hello!\nHow can I help?")
    end

    it 'finishes the generation span immediately' do
      observer.on_message(assistant_message)

      generation_span = created_spans.find { |s| s.name == 'claude_agent.generation' }
      expect(generation_span.finished).to be true
    end
  end

  describe '#on_message with ToolUseBlock and ToolResultBlock' do
    let(:init_message) do
      ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
    end

    let(:assistant_with_tool) do
      ClaudeAgentSDK::AssistantMessage.new(
        content: [
          ClaudeAgentSDK::TextBlock.new(text: 'Let me read that file.'),
          ClaudeAgentSDK::ToolUseBlock.new(
            id: 'toolu_abc',
            name: 'Read',
            input: { file_path: '/tmp/test.rb' }
          )
        ],
        model: 'claude-sonnet-4',
        usage: { input_tokens: 50, output_tokens: 30 }
      )
    end

    let(:user_with_tool_result) do
      ClaudeAgentSDK::UserMessage.new(
        content: [
          ClaudeAgentSDK::ToolResultBlock.new(
            tool_use_id: 'toolu_abc',
            content: 'puts "hello"',
            is_error: false
          )
        ]
      )
    end

    before do
      observer.on_message(init_message)
      created_spans.clear
    end

    it 'opens a tool span for ToolUseBlock' do
      observer.on_message(assistant_with_tool)

      tool_spans = created_spans.select { |s| s.name == 'claude_agent.tool.Read' }
      expect(tool_spans.length).to eq(1)

      span = tool_spans.first
      expect(span.attributes['tool.name']).to eq('Read')
      expect(span.attributes['input.value']).to include('file_path')
      expect(span.attributes['input.mime_type']).to eq('application/json')
      expect(span.finished).to be false
    end

    it 'closes the tool span when ToolResultBlock arrives' do
      observer.on_message(assistant_with_tool)
      tool_span = created_spans.find { |s| s.name == 'claude_agent.tool.Read' }

      observer.on_message(user_with_tool_result)

      expect(tool_span.finished).to be true
      expect(tool_span.attributes['output.value']).to eq('puts "hello"')
    end

    it 'sets error status on tool span when is_error is true' do
      observer.on_message(assistant_with_tool)

      error_result = ClaudeAgentSDK::UserMessage.new(
        content: [
          ClaudeAgentSDK::ToolResultBlock.new(
            tool_use_id: 'toolu_abc',
            content: 'file not found',
            is_error: true
          )
        ]
      )
      observer.on_message(error_result)

      tool_span = created_spans.find { |s| s.name == 'claude_agent.tool.Read' }
      expect(tool_span.status).not_to be_nil
      expect(tool_span.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
    end
  end

  describe '#on_message with ResultMessage' do
    let(:init_message) do
      ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
    end

    let(:result_message) do
      ClaudeAgentSDK::ResultMessage.new(
        subtype: 'success',
        duration_ms: 1500,
        duration_api_ms: 1000,
        is_error: false,
        num_turns: 2,
        session_id: 'sess-1',
        total_cost_usd: 0.0042,
        usage: { input_tokens: 200, output_tokens: 100 },
        stop_reason: 'end_turn'
      )
    end

    before do
      observer.on_message(init_message)
    end

    it 'finishes the root span with cost and usage attributes' do
      root_span = created_spans.find { |s| s.name == 'claude_agent.session' }

      observer.on_message(result_message)

      expect(root_span.finished).to be true
      expect(root_span.attributes['gen_ai.usage.cost']).to eq(0.0042)
      expect(root_span.attributes['claude_agent.duration_ms']).to eq(1500)
      expect(root_span.attributes['claude_agent.num_turns']).to eq(2)
      expect(root_span.attributes['claude_agent.stop_reason']).to eq('end_turn')
      expect(root_span.attributes['gen_ai.usage.input_tokens']).to eq(200)
      expect(root_span.attributes['gen_ai.usage.output_tokens']).to eq(100)
    end

    it 'sets OpenInference token and cost attributes' do
      root_span = created_spans.find { |s| s.name == 'claude_agent.session' }

      observer.on_message(result_message)

      expect(root_span.attributes['llm.token_count.prompt']).to eq(200)
      expect(root_span.attributes['llm.token_count.completion']).to eq(100)
      expect(root_span.attributes['llm.token_count.total']).to eq(300)
      expect(root_span.attributes['llm.cost.total']).to eq(0.0042)
    end

    it 'captures input from on_user_prompt and output from last AssistantMessage' do
      root_span = created_spans.find { |s| s.name == 'claude_agent.session' }

      # Simulate: prompt → assistant response → result
      observer.on_user_prompt('What is 2+2?')
      assistant_msg = ClaudeAgentSDK::AssistantMessage.new(
        content: [ClaudeAgentSDK::TextBlock.new(text: 'The answer is 4.')],
        model: 'claude-sonnet-4',
        usage: { input_tokens: 10, output_tokens: 8 }
      )

      observer.on_message(assistant_msg)
      observer.on_message(result_message)

      expect(root_span.attributes['input.value']).to eq('What is 2+2?')
      expect(root_span.attributes['output.value']).to eq('The answer is 4.')
    end

    it 'only captures the first prompt via on_user_prompt' do
      root_span = created_spans.find { |s| s.name == 'claude_agent.session' }

      observer.on_user_prompt('First prompt')
      observer.on_user_prompt('Second prompt')
      observer.on_message(result_message)

      expect(root_span.attributes['input.value']).to eq('First prompt')
    end

    it 'applies buffered prompt when on_user_prompt is called before InitMessage' do
      # This is the real call order: prompt → init → messages → result
      fresh_observer = described_class.new
      spans_before = created_spans.length

      fresh_observer.on_user_prompt('Buffered prompt')
      fresh_observer.on_message(init_message)

      # Find the root span created by the fresh observer (not the before block's)
      root_span = created_spans[spans_before..].find { |s| s.name == 'claude_agent.session' }
      expect(root_span.attributes['input.value']).to eq('Buffered prompt')
    end

    it 'sets error status when is_error is true' do
      error_result = ClaudeAgentSDK::ResultMessage.new(
        subtype: 'error',
        is_error: true,
        stop_reason: 'max_turns',
        duration_ms: 500,
        duration_api_ms: 400,
        num_turns: 1,
        session_id: 'sess-1',
        usage: {}
      )

      observer.on_message(error_result)

      root_span = created_spans.find { |s| s.name == 'claude_agent.session' }
      expect(root_span.status).not_to be_nil
      expect(root_span.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
    end
  end

  describe '#on_message with APIRetryMessage' do
    before do
      init_msg = ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
      observer.on_message(init_msg)
    end

    it 'records an api_retry event on the root span' do
      retry_msg = ClaudeAgentSDK::APIRetryMessage.new(
        subtype: 'api_retry', data: {},
        attempt: 2, max_retries: 5, retry_delay_ms: 1000,
        error_status: 429, error: 'rate limited'
      )

      observer.on_message(retry_msg)

      root_span = created_spans.find { |s| s.name == 'claude_agent.session' }
      expect(root_span.events.length).to eq(1)
      expect(root_span.events.first[:name]).to eq('api_retry')
      expect(root_span.events.first[:attributes]['attempt']).to eq(2)
    end
  end

  describe '#on_error' do
    before do
      init_msg = ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
      observer.on_message(init_msg)
    end

    it 'records exception on root span' do
      error = RuntimeError.new('connection lost')
      observer.on_error(error)

      root_span = created_spans.find { |s| s.name == 'claude_agent.session' }
      expect(root_span.events.length).to eq(1)
      expect(root_span.events.first[:name]).to eq('exception')
      expect(root_span.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
    end

    it 'gives an error that arrives before any InitMessage a finished session span of its own' do
      fresh_observer = described_class.new
      spans_before = created_spans.length

      fresh_observer.on_error(RuntimeError.new('test'))

      spans = created_spans[spans_before..]
      expect(spans.map(&:name)).to eq(['claude_agent.session'])
      expect(spans.first).to have_attributes(finished: true)
      expect(spans.first.status).to have_attributes(code: OpenTelemetry::Trace::Status::ERROR, description: 'test')
      expect(spans.first.events.map { |event| event[:name] }).to eq(['exception'])
    end

    # The CLI exits non-zero after an error result, so query() raises a
    # ResultError when the trace has already ended. That trace reports the
    # failure; a second session span for it would be a duplicate.
    it 'adds no span for an error that follows a finished trace' do
      observer.on_message(
        ClaudeAgentSDK::ResultMessage.new(
          subtype: 'error_during_execution', is_error: true, duration_ms: 1, duration_api_ms: 1,
          num_turns: 1, session_id: 'sess-1', usage: {}
        )
      )
      observer.on_error(ClaudeAgentSDK::ProcessError.new('Claude Code returned an error result: boom', exit_code: 1))

      expect(created_spans.map(&:name)).to eq(['claude_agent.session'])
      expect(created_spans.first.events).to be_empty
    end
  end

  describe '#on_close' do
    before do
      init_msg = ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
      observer.on_message(init_msg)
    end

    it 'finishes the root span' do
      root_span = created_spans.find { |s| s.name == 'claude_agent.session' }
      observer.on_close

      expect(root_span.finished).to be true
    end

    it 'finishes any open tool spans' do
      assistant_msg = ClaudeAgentSDK::AssistantMessage.new(
        content: [
          ClaudeAgentSDK::ToolUseBlock.new(id: 'toolu_1', name: 'Bash', input: { command: 'ls' })
        ],
        model: 'claude-sonnet-4',
        usage: {}
      )
      observer.on_message(assistant_msg)

      tool_span = created_spans.find { |s| s.name == 'claude_agent.tool.Bash' }
      expect(tool_span.finished).to be false

      observer.on_close

      expect(tool_span.finished).to be true
    end

    it 'is safe to call multiple times' do
      observer.on_close
      expect { observer.on_close }.not_to raise_error
    end
  end

  describe 'default_attributes' do
    it 'merges custom attributes into root span' do
      custom_observer = described_class.new(
        'user.id' => 'user-42',
        'langfuse.session.id' => 'my-session'
      )

      init_msg = ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
      custom_observer.on_message(init_msg)

      root_span = created_spans.find { |s| s.name == 'claude_agent.session' }
      expect(root_span.attributes['user.id']).to eq('user-42')
      expect(root_span.attributes['langfuse.session.id']).to eq('my-session')
    end
  end
  describe 'trace hygiene across observer reuse' do
    let(:init_message) do
      ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
    end

    def result_message(result: nil, total_cost_usd: 0.0, session_id: 'sess-1', since_last_result: nil)
      ClaudeAgentSDK::ResultMessage.new(
        subtype: 'success', duration_ms: 1, duration_api_ms: 1, is_error: false,
        num_turns: 1, session_id: session_id, total_cost_usd: total_cost_usd,
        model_usage_since_last_result: since_last_result,
        usage: { input_tokens: 1, output_tokens: 1 }, result: result
      )
    end

    # One entry per model, as the CLI sends it.
    def spent(*costs)
      costs.each_with_index.to_h { |cost, i| [:"claude-model-#{i}", { inputTokens: 1, outputTokens: 1, costUSD: cost }] }
    end

    def run_turn(target, **result)
      target.on_message(init_message)
      target.on_message(result_message(**result))
    end

    def session_costs
      costs = session_spans.map { |span| span.attributes.values_at('gen_ai.usage.cost', 'llm.cost.total') }
      expect(costs).to all(satisfy { |gen_ai, llm| gen_ai == llm })
      costs.map(&:first)
    end

    def assistant_with(text: nil, tool_id: nil)
      content = []
      content << ClaudeAgentSDK::TextBlock.new(text: text) if text
      content << ClaudeAgentSDK::ToolUseBlock.new(id: tool_id, name: 'Bash', input: {}) if tool_id
      ClaudeAgentSDK::AssistantMessage.new(content: content, model: 'claude-sonnet-4')
    end

    def tool_result(tool_use_id, content)
      ClaudeAgentSDK::UserMessage.new(
        content: [ClaudeAgentSDK::ToolResultBlock.new(tool_use_id: tool_use_id, content: content, is_error: false)]
      )
    end

    def session_spans
      created_spans.select { |s| s.name == 'claude_agent.session' }
    end

    # Costs of issue #194: a new session, the same one resumed, a fork of it.
    [true, false].each do |fresh|
      it "records each turn's own cost after a resume and a fork, with #{fresh ? 'a new observer per turn' : 'one observer'}" do
        [['a', 0.0036, 0.0036], ['a', 0.0046, 0.001], ['b', 0.0048, 0.0002]].each do |session, total, cost|
          run_turn(fresh ? described_class.new : observer,
                   session_id: session, total_cost_usd: total, since_last_result: spent(cost))
        end

        expect(session_costs).to eq([0.0036, 0.001, 0.0002])
      end
    end

    it 'adds up the cost of every model a turn used' do
      run_turn(observer, total_cost_usd: 5.0, since_last_result: spent(0.25, 0.5))

      expect(session_costs).to eq([0.75])
    end

    it 'records a cost of zero when the CLI reports that a turn spent nothing' do
      run_turn(observer, total_cost_usd: 5.0, since_last_result: {})

      expect(session_costs).to eq([0.0])
    end

    it 'records the reported cost when the result has no running total' do
      run_turn(observer, total_cost_usd: nil, since_last_result: spent(0.25))

      expect(session_costs).to eq([0.25])
    end

    it 'measures a result without the field from the running total of the one before' do
      run_turn(observer, total_cost_usd: 5.0, since_last_result: spent(0.25))
      run_turn(observer, total_cost_usd: 5.5)

      expect(session_costs).to eq([0.25, 0.5])
    end

    it 'falls back to the running total when the field has no readable cost',
       rbs_incompatible: 'passes malformed model_usage_since_last_result values' do
      [[], 'free', { m: nil }, { m: {} }, { m: { costUSD: '1' } }, { m: { costUSD: 1 }, n: {} }].each do |malformed|
        run_turn(described_class.new, total_cost_usd: 0.5, since_last_result: malformed)
      end

      expect(session_costs).to eq([0.5] * 6)
    end

    it 'reads String keys, as in a session transcript',
       rbs_incompatible: 'builds a ResultMessage with a String-keyed usage Hash' do
      run_turn(observer, total_cost_usd: 5.0, since_last_result: { 'claude-model' => { 'costUSD' => 0.25 } })

      expect(session_costs).to eq([0.25])
    end

    it 'states a cost of zero on every generation span, so that Langfuse does not price it too' do
      observer.on_message(init_message)
      2.times { observer.on_message(assistant_with(text: 'hi')) }

      details = created_spans.select { |s| s.name == 'claude_agent.generation' }
                             .map { |s| s.attributes['langfuse.observation.cost_details'] }
      expect(details).to eq(['{"total":0}'] * 2)
      expect(session_spans.first.attributes).not_to have_key('langfuse.observation.cost_details')
    end

    it 'records only each increment of the cumulative cost across turns, including a zero-cost turn' do
      [0.0045, 0.0135, 0.0135].each do |total|
        observer.on_message(init_message)
        observer.on_message(result_message(total_cost_usd: total))
      end

      %w[gen_ai.usage.cost llm.cost.total].each do |key|
        costs = session_spans.map { |span| span.attributes.fetch(key) }
        expect(costs).to match([be_within(1e-10).of(0.0045), be_within(1e-10).of(0.009), 0.0])
        expect(costs.sum).to be_within(1e-10).of(0.0135)
      end
    end

    it 'omits missing costs without losing the last known cumulative baseline' do
      [nil, 0.0045, nil, 0.0135].each do |total|
        observer.on_message(init_message)
        observer.on_message(result_message(total_cost_usd: total))
      end

      %w[gen_ai.usage.cost llm.cost.total].each do |key|
        expect(session_spans[0].attributes).not_to have_key(key)
        expect(session_spans[2].attributes).not_to have_key(key)
        expect(session_spans[1].attributes[key]).to eq(0.0045)
        expect(session_spans[3].attributes[key]).to be_within(1e-10).of(0.009)
      end
    end

    it 'starts a fresh cost baseline for a changed session ID, even when its total is higher' do
      observer.on_message(init_message)
      observer.on_message(result_message(total_cost_usd: 0.01))
      reset_init = init_message.dup
      reset_init.session_id = 'cleared-session'
      observer.on_message(reset_init)
      observer.on_message(result_message(total_cost_usd: 0.03, session_id: 'cleared-session'))

      expect(session_spans.last.attributes['llm.cost.total']).to eq(0.03)
    end

    it 'starts a fresh baseline when a counter resets without a changed session ID' do
      [0.07, 0.02, 0.03].each do |total|
        observer.on_message(init_message)
        observer.on_message(result_message(total_cost_usd: total))
      end

      expect(session_spans[1].attributes['llm.cost.total']).to eq(0.02)
      expect(session_spans[2].attributes['llm.cost.total']).to be_within(1e-10).of(0.01)
    end

    it 'forgets cumulative cost on close when reusing an observer for the same session ID' do
      observer.on_message(init_message)
      observer.on_message(result_message(total_cost_usd: 0.01))
      observer.on_close
      observer.on_message(init_message)
      observer.on_message(result_message(total_cost_usd: 0.03))

      expect(session_spans.last.attributes['llm.cost.total']).to eq(0.03)
    end

    it 'retains the cost baseline when an interrupted trace is superseded without a result' do
      observer.on_message(init_message)
      observer.on_message(result_message(total_cost_usd: 0.0045))
      observer.on_message(init_message)
      observer.on_message(init_message)
      observer.on_message(result_message(total_cost_usd: 0.0135))

      expect(session_spans[1].attributes).not_to have_key('llm.cost.total')
      expect(session_spans.last.attributes['llm.cost.total']).to be_within(1e-10).of(0.009)
    end

    it 'labels a later trace with its own prompt after a full lifecycle' do
      observer.on_user_prompt('First prompt')
      observer.on_message(init_message)
      observer.on_message(result_message)
      observer.on_close

      observer.on_user_prompt('Second prompt')
      observer.on_message(init_message)

      expect(session_spans.last.attributes['input.value']).to eq('Second prompt')
    end

    it 'resets the prompt buffer when the session ends without a ResultMessage (break/error path)' do
      observer.on_user_prompt('First prompt')
      observer.on_message(init_message)
      observer.on_close # no result — user break or stream error

      observer.on_user_prompt('Second prompt')
      observer.on_message(init_message)

      expect(session_spans.last.attributes['input.value']).to eq('Second prompt')
    end

    it 'captures the new turn prompt after a ResultMessage ends the previous trace' do
      observer.on_user_prompt('Turn one')
      observer.on_message(init_message)
      observer.on_message(result_message)
      # multi-turn Client: CLI emits init per turn, no on_close between
      observer.on_user_prompt('Turn two')
      observer.on_message(init_message)

      expect(session_spans.last.attributes['input.value']).to eq('Turn two')
    end

    it 'does not leak the previous query output into a later trace' do
      observer.on_message(init_message)
      observer.on_message(assistant_with(text: 'Old answer'))
      observer.on_message(result_message(result: 'Old answer'))
      observer.on_close

      observer.on_message(init_message)
      observer.on_message(result_message)

      expect(session_spans.last.attributes['output.value']).to be_nil
    end

    it 'finishes a dangling root span when a new InitMessage arrives without a ResultMessage' do
      observer.on_message(init_message)
      observer.on_message(init_message)

      expect(session_spans.length).to eq(2)
      expect(session_spans.first.finished).to be(true)
      expect(session_spans.last.finished).to be(false)
    end

    # L6: the first-prompt-forever latch dropped the next turn's prompt when
    # an init superseded an interrupted turn (/clear): the latch was still
    # held by the old prompt when the new one arrived, and the buffers were
    # only reset afterwards, at the new init.
    it 'labels the new trace with the new prompt when an init supersedes an interrupted turn' do
      observer.on_user_prompt('First prompt')
      observer.on_message(init_message)
      # turn interrupted: next init arrives with no ResultMessage and no on_close
      observer.on_user_prompt('Second prompt') # dropped by the latch pre-fix
      observer.on_message(init_message)

      expect(session_spans.last.attributes['input.value']).to eq('Second prompt')
    end

    it 'labels the next trace with a prompt queued mid-turn (before the ResultMessage)' do
      observer.on_user_prompt('Turn one')
      observer.on_message(init_message)
      observer.on_user_prompt('Turn two, queued early') # sent while turn one still streams
      observer.on_message(result_message)
      observer.on_message(init_message) # turn two begins

      expect(session_spans.last.attributes['input.value']).to eq('Turn two, queued early')
    end

    it 'does not leak a pending prompt across on_close into a new session' do
      observer.on_user_prompt('First prompt')
      observer.on_message(init_message)
      observer.on_user_prompt('Interrupted leftover')
      observer.on_close

      observer.on_message(init_message)

      expect(session_spans.last.attributes['input.value']).to be_nil
    end

    it 'finishes open tool spans from the superseded trace' do
      observer.on_message(init_message)
      observer.on_message(assistant_with(tool_id: 'toolu_1'))
      observer.on_message(init_message)

      tool_span = created_spans.find { |s| s.name == 'claude_agent.tool.Bash' }
      expect(tool_span.finished).to be(true)

      observer.on_message(tool_result('toolu_1', 'late'))
      expect(tool_span.attributes).not_to have_key('output.value')
    end

    it 'finishes a tool span left pending at the ResultMessage and detaches it from later results' do
      observer.on_message(init_message)
      observer.on_message(assistant_with(tool_id: 'toolu_1'))
      observer.on_message(result_message)

      tool_span = created_spans.find { |s| s.name == 'claude_agent.tool.Bash' }
      expect(tool_span.finished).to be(true)

      observer.on_message(init_message)
      observer.on_message(tool_result('toolu_1', 'late'))
      expect(tool_span.attributes).not_to have_key('output.value')
    end
  end

  describe 'cache token usage attributes' do
    let(:init_message) do
      ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
    end

    def assistant_with_usage(usage)
      ClaudeAgentSDK::AssistantMessage.new(
        content: [ClaudeAgentSDK::TextBlock.new(text: 'hi')],
        model: 'claude-sonnet-4',
        usage: usage
      )
    end

    def result_with_usage(usage)
      ClaudeAgentSDK::ResultMessage.new(
        subtype: 'success', duration_ms: 1, duration_api_ms: 1, is_error: false,
        num_turns: 1, session_id: 'sess-1', total_cost_usd: 0.01, usage: usage
      )
    end

    it 'emits cache token attributes on generation spans' do
      observer.on_message(init_message)
      observer.on_message(assistant_with_usage(
                            input_tokens: 2, output_tokens: 4,
                            cache_creation_input_tokens: 11_648, cache_read_input_tokens: 26_069
                          ))

      span = created_spans.find { |s| s.name == 'claude_agent.generation' }
      expect(span.attributes['gen_ai.usage.input_tokens']).to eq(2)
      expect(span.attributes['gen_ai.usage.cache_creation_input_tokens']).to eq(11_648)
      expect(span.attributes['gen_ai.usage.cache_read_input_tokens']).to eq(26_069)
    end

    it 'emits cache tokens and OpenInference prompt details on the root span' do
      observer.on_message(init_message)
      observer.on_message(result_with_usage(
                            input_tokens: 2, output_tokens: 4,
                            cache_creation_input_tokens: 11_648, cache_read_input_tokens: 26_069
                          ))

      span = created_spans.find { |s| s.name == 'claude_agent.session' }
      expect(span.attributes['gen_ai.usage.cache_creation_input_tokens']).to eq(11_648)
      expect(span.attributes['gen_ai.usage.cache_read_input_tokens']).to eq(26_069)
      expect(span.attributes['llm.token_count.prompt_details.cache_read']).to eq(26_069)
      expect(span.attributes['llm.token_count.prompt_details.cache_write']).to eq(11_648)
      # gen_ai.usage.* keep the raw exclusive values (Langfuse prices additively)
      expect(span.attributes['gen_ai.usage.input_tokens']).to eq(2)
      # OpenInference prompt/total INCLUDE cache tokens (subset semantics)
      expect(span.attributes['llm.token_count.prompt']).to eq(2 + 11_648 + 26_069)
      expect(span.attributes['llm.token_count.total']).to eq(2 + 11_648 + 26_069 + 4)
    end

    it 'reads string-keyed usage from session transcripts',
       rbs_incompatible: 'builds a ResultMessage with a String-keyed usage Hash' do
      observer.on_message(init_message)
      observer.on_message(result_with_usage(
                            'input_tokens' => 1, 'output_tokens' => 1, 'cache_read_input_tokens' => 500
                          ))

      span = created_spans.find { |s| s.name == 'claude_agent.session' }
      expect(span.attributes['gen_ai.usage.cache_read_input_tokens']).to eq(500)
      expect(span.attributes['gen_ai.usage.input_tokens']).to eq(1)
    end

    it 'omits cache attributes when usage has none' do
      observer.on_message(init_message)
      observer.on_message(result_with_usage(input_tokens: 1, output_tokens: 1))

      span = created_spans.find { |s| s.name == 'claude_agent.session' }
      expect(span.attributes).not_to have_key('gen_ai.usage.cache_read_input_tokens')
      expect(span.attributes).not_to have_key('llm.token_count.prompt_details.cache_read')
    end
  end

  describe 'tool output serialization' do
    let(:init_message) do
      ClaudeAgentSDK::InitMessage.new(
        subtype: 'init', data: {}, uuid: nil, session_id: 'sess-1',
        model: 'claude-sonnet-4', cwd: nil, claude_code_version: nil,
        permission_mode: nil, tools: nil, mcp_servers: nil, agents: nil,
        api_key_source: nil, betas: nil, slash_commands: nil, output_style: nil,
        skills: nil, plugins: nil, fast_mode_state: nil
      )
    end

    def open_tool_span(tool_use_id)
      observer.on_message(init_message)
      assistant = ClaudeAgentSDK::AssistantMessage.new(
        content: [ClaudeAgentSDK::ToolUseBlock.new(id: tool_use_id, name: 'Read', input: {})],
        model: 'claude-sonnet-4'
      )
      observer.on_message(assistant)
      created_spans.find { |s| s.name == 'claude_agent.tool.Read' }
    end

    def deliver_result(tool_use_id, content)
      observer.on_message(
        ClaudeAgentSDK::UserMessage.new(
          content: [
            ClaudeAgentSDK::ToolResultBlock.new(tool_use_id: tool_use_id, content: content, is_error: false)
          ]
        )
      )
    end

    it 'serializes Array tool-result content as JSON' do
      span = open_tool_span('toolu_abc')
      deliver_result('toolu_abc', [{ type: 'text', text: 'hello world' }])

      expect(span.attributes['output.value']).to eq('[{"type":"text","text":"hello world"}]')
      expect(span.attributes['output.mime_type']).to eq('application/json')
    end

    it 'tags String tool-result content text/plain' do
      span = open_tool_span('toolu_abc')
      deliver_result('toolu_abc', 'plain text result')

      expect(span.attributes['output.value']).to eq('plain text result')
      expect(span.attributes['output.mime_type']).to eq('text/plain')
    end

    it 'omits output.value for nil tool-result content' do
      span = open_tool_span('toolu_abc')
      deliver_result('toolu_abc', nil)

      expect(span.attributes).not_to have_key('output.value')
      expect(span.finished).to be(true)
    end
  end

  # The CLI sends one `assistant` frame PER CONTENT BLOCK, and every frame of
  # one API response repeats that response's message id and usage snapshot.
  # The hand-built messages above hold a whole response in one message with
  # no id, a shape the CLI does not send, so these examples replay a recorded
  # turn instead (spec/fixtures/cli_frames/README.md).
  describe 'token usage on generation spans, from recorded CLI frames' do
    let(:frames) do
      path = File.expand_path('../../fixtures/cli_frames/tool_turn.jsonl', __dir__)
      File.readlines(path).map { |line| JSON.parse(line, symbolize_names: true) }
    end
    let(:assistant_frames) { frames.select { |frame| frame[:type] == 'assistant' } }
    let(:token_keys) { %i[input_tokens output_tokens cache_creation_input_tokens cache_read_input_tokens] }

    # Hands frames to the observer the way a session does: Query drops the
    # `sdk_host_only` state frames, everything else is parsed and observed.
    def replay(frames)
      frames.each do |frame|
        next if frame[:subtype] == 'session_state_changed' && frame[:sdk_host_only] == true

        observer.on_message(ClaudeAgentSDK::MessageParser.parse(frame))
      end
    end

    def recorded_init
      ClaudeAgentSDK::MessageParser.parse(frames.find { |frame| frame[:subtype] == 'init' })
    end

    def recorded_result
      ClaudeAgentSDK::MessageParser.parse(frames.find { |frame| frame[:type] == 'result' })
    end

    # A recorded assistant frame with another message id / usage, for frame
    # orders the recording does not contain.
    def assistant_frame(id:, usage: assistant_frames.last.dig(:message, :usage))
      frame = assistant_frames.last
      ClaudeAgentSDK::MessageParser.parse(frame.merge(message: frame[:message].merge(id: id, usage: usage)))
    end

    def generation_spans
      created_spans.select { |span| span.name == 'claude_agent.generation' }
    end

    def token_usage(span)
      token_keys.select { |key| span.attributes.key?("gen_ai.usage.#{key}") }
                .to_h { |key| [key, span.attributes["gen_ai.usage.#{key}"]] }
    end

    it 'replays a turn in which each API response spans two frames that repeat one usage snapshot' do
      by_message_id = assistant_frames.group_by { |frame| frame.dig(:message, :id) }

      expect(by_message_id.keys).to all(start_with('msg_'))
      expect(by_message_id.values.map(&:length)).to eq([2, 2])
      expect(assistant_frames.map { |frame| frame.dig(:message, :content).map { |block| block[:type] } })
        .to eq([%w[thinking], %w[tool_use], %w[thinking], %w[text]])
      by_message_id.each_value do |group|
        expect(group.map { |frame| frame.dig(:message, :usage) }.uniq.length).to eq(1)
      end
    end

    it 'still emits one generation span per assistant frame' do
      replay(frames)

      expect(generation_spans.length).to eq(4)
      expect(generation_spans).to all(have_attributes(finished: true))
    end

    it 'attaches the usage of an API response to the first of its generation spans only' do
      replay(frames)

      first_frames = assistant_frames.uniq { |frame| frame.dig(:message, :id) }
      expected = assistant_frames.map do |frame|
        first_frames.any? { |first| first.equal?(frame) } ? frame.dig(:message, :usage).slice(*token_keys) : {}
      end
      expect(expected.map(&:empty?)).to eq([false, true, false, true])
      expect(generation_spans.map { |span| token_usage(span) }).to eq(expected)
    end

    it 'reports the same input-side token usage on generation spans as the ResultMessage' do
      replay(frames)

      input_side = %i[input_tokens cache_read_input_tokens cache_creation_input_tokens]
      summed = input_side.to_h { |key| [key, generation_spans.sum { |span| token_usage(span).fetch(key, 0) }] }

      expect(summed).to eq(input_tokens: 18, cache_read_input_tokens: 45_028, cache_creation_input_tokens: 4928)
      expect(summed).to eq(recorded_result.usage.slice(*input_side))
    end

    # Every frame carries the snapshot taken when the response started, so a
    # generation span cannot know the response's final output count; the
    # ResultMessage, and with it the session span, can.
    it 'leaves the authoritative totals, output tokens included, to the session span' do
      replay(frames)

      session_span = created_spans.find { |span| span.name == 'claude_agent.session' }
      expect(token_usage(session_span)).to eq(recorded_result.usage.slice(*token_keys))
      expect(token_usage(session_span)).to include(output_tokens: 161)
      expect(generation_spans.sum { |span| token_usage(span).fetch(:output_tokens, 0) }).to eq(4 + 2)
    end

    it 'opens the tool span on the tool_use frame and closes it on the tool result frame' do
      replay(frames)

      tool_span = created_spans.find { |span| span.name == 'claude_agent.tool.Bash' }
      expect(tool_span).to have_attributes(finished: true)
      expect(tool_span.attributes).to include(
        'input.value' => '{"command":"echo placeholder","description":"placeholder"}',
        'output.value' => 'placeholder'
      )
    end

    # Constructed order: two subagents answering at once interleave the
    # frames of their responses.
    it 'tells the frames of interleaved API responses apart by message id' do
      observer.on_message(recorded_init)
      %w[msg_a msg_b msg_a msg_b].each { |id| observer.on_message(assistant_frame(id: id)) }

      expect(generation_spans.map { |span| token_usage(span).empty? }).to eq([false, false, true, true])
    end

    it 'keeps the usage for a later frame when the first frame of a response carries none' do
      observer.on_message(recorded_init)
      observer.on_message(assistant_frame(id: 'msg_a', usage: nil))
      observer.on_message(assistant_frame(id: 'msg_a'))
      observer.on_message(assistant_frame(id: 'msg_a'))

      expect(generation_spans.map { |span| token_usage(span).empty? }).to eq([true, false, true])
    end

    it 'keeps usage on every span when messages carry no id to group them by' do
      observer.on_message(recorded_init)
      2.times { observer.on_message(assistant_frame(id: nil)) }

      expect(generation_spans.map { |span| token_usage(span).empty? }).to eq([false, false])
    end

    it 'remembers message ids for one trace only' do
      observer.on_message(recorded_init)
      observer.on_message(assistant_frame(id: 'msg_a'))
      observer.on_message(recorded_result) # the trace ends
      observer.on_message(recorded_init)
      observer.on_message(assistant_frame(id: 'msg_a'))
      observer.on_message(recorded_init) # superseded without a result
      observer.on_message(assistant_frame(id: 'msg_a'))
      observer.on_close
      observer.on_message(recorded_init)
      observer.on_message(assistant_frame(id: 'msg_a'))

      expect(generation_spans.map { |span| token_usage(span).empty? }).to eq([false, false, false, false])
    end
  end

  # A CLI that cannot be found or started, an initialize that fails or times
  # out, a process that dies before its first frame: the session never sends
  # an InitMessage, so there is no trace to record the error on.
  describe 'a session that fails before its first InitMessage' do
    let(:error) { ClaudeAgentSDK::CLINotFoundError.new('Claude Code not found at: /nonexistent/claude') }
    let(:init_message) do
      ClaudeAgentSDK::InitMessage.new(subtype: 'init', session_id: 'sess-1', model: 'claude-sonnet-4')
    end
    let(:result_message) do
      ClaudeAgentSDK::ResultMessage.new(
        subtype: 'success', is_error: false, duration_ms: 1, duration_api_ms: 1, num_turns: 1,
        session_id: 'sess-1', usage: {}
      )
    end

    before do
      # As the outer capture, and counting how often each span is finished.
      allow_any_instance_of(OpenTelemetry::MockTracer).to receive(:start_span) do |_tracer, name, **kwargs|
        span = OpenTelemetry::MockSpan.new(name, kwargs[:attributes] || {})
        allow(span).to receive(:finish).and_call_original
        created_spans << span
        span
      end
    end

    def error_span?(span)
      span.status&.code == OpenTelemetry::Trace::Status::ERROR && span.events.map { |event| event[:name] } == ['exception']
    end

    it 'exports a session span with the exception, error status and the prompt, and nothing an init would add' do
      observer.on_user_prompt('Fix the bug')
      observer.on_error(error)

      expect(created_spans.map(&:name)).to eq(['claude_agent.session'])
      span = created_spans.first
      expect(span.attributes).to eq(
        'gen_ai.system' => 'anthropic', 'openinference.span.kind' => 'AGENT',
        'langfuse.observation.type' => 'agent', 'input.mime_type' => 'text/plain',
        'output.mime_type' => 'text/plain', 'input.value' => 'Fix the bug'
      )
      expect(span.status).to have_attributes(code: OpenTelemetry::Trace::Status::ERROR, description: error.message)
      expect(span.events).to eq(
        [{ name: 'exception', attributes: { 'exception.type' => 'ClaudeAgentSDK::CLINotFoundError',
                                            'exception.message' => error.message } }]
      )
    end

    # Client#connect notifies on_error and never on_close when it fails
    # before the handshake; an unfinished span is never exported.
    it 'finishes that span in on_error, without waiting for an on_close' do
      observer.on_error(error)

      expect(created_spans.first).to have_attributes(finished: true)
    end

    it 'does not finish it a second time when on_close follows, as it does in query()' do
      observer.on_error(error)
      observer.on_close

      expect(created_spans.length).to eq(1)
      expect(created_spans.first).to have_received(:finish).once
    end

    it 'adds the default attributes of the observer' do
      tagged = described_class.new('langfuse.session.id' => 'checkout-42', 'user.id' => 'user-7')
      tagged.on_error(error)

      expect(created_spans.first.attributes).to include('langfuse.session.id' => 'checkout-42', 'user.id' => 'user-7')
    end

    it 'does not carry the prompt of the failed session into the next trace' do
      observer.on_user_prompt('Failed prompt')
      observer.on_error(error)
      observer.on_message(init_message) # a retry on the same observer; no on_close came in between

      expect(created_spans.map { |span| span.attributes['input.value'] }).to eq(['Failed prompt', nil])
    end

    it 'labels a retry after the failure with its own prompt' do
      observer.on_user_prompt('Failed prompt')
      observer.on_error(error)
      observer.on_close
      observer.on_user_prompt('Retry prompt')
      observer.on_message(init_message)

      expect(created_spans.map { |span| span.attributes['input.value'] }).to eq(['Failed prompt', 'Retry prompt'])
      expect(created_spans.map { |span| error_span?(span) }).to eq([true, false])
    end

    it 'gives every error that surfaces before the first InitMessage its own finished span' do
      observer.on_error(error)
      observer.on_error(ClaudeAgentSDK::CLIConnectionError.new('Not connected'))

      expect(created_spans.map { |span| span.status.description }).to eq([error.message, 'Not connected'])
      expect(created_spans).to all(have_attributes(finished: true))
    end

    it 'reports a failed start again once the observer has been closed' do
      observer.on_message(init_message)
      observer.on_message(result_message)
      observer.on_close
      observer.on_error(error)

      expect(created_spans.map { |span| error_span?(span) }).to eq([false, true])
      expect(created_spans).to all(have_attributes(finished: true))
    end

    it 'stays silent for an error between two traces of one session' do
      observer.on_message(init_message)
      observer.on_message(result_message)
      observer.on_error(ClaudeAgentSDK::CLIConnectionError.new('Not connected'))
      observer.on_message(init_message)

      expect(created_spans.map { |span| error_span?(span) }).to eq([false, false])
    end

    describe 'through the public entry points' do
      # The real transport, pointed at a CLI that is not there.
      let(:options) { ClaudeAgentSDK::ClaudeAgentOptions.new(observers: [observer], cli_path: '/nonexistent/claude') }

      it 'leaves one finished error span when query() cannot start the CLI' do
        context = { span: Object.new }

        OpenTelemetry::Context.with_current(context) do
          expect { ClaudeAgentSDK.query(prompt: 'hello', options: options) { |_message| nil } }
            .to raise_error(ClaudeAgentSDK::CLINotFoundError)
        end

        expect(created_spans.map(&:name)).to eq(['claude_agent.session'])
        expect(error_span?(created_spans.first)).to be(true)
        expect(created_spans.first).to have_attributes(finished: true, parent_context: context)
        expect(created_spans.first).to have_received(:finish).once
      end

      it 'leaves one finished error span when Client#connect cannot start the CLI, though no on_close follows' do
        notified = []
        recorder = Object.new.extend(ClaudeAgentSDK::Observer)
        recorder.define_singleton_method(:on_error) { |_error| notified << :on_error }
        recorder.define_singleton_method(:on_close) { notified << :on_close }
        both = ClaudeAgentSDK::ClaudeAgentOptions.new(observers: [recorder, observer], cli_path: options.cli_path)
        context = { span: Object.new }

        OpenTelemetry::Context.with_current(context) do
          expect { ClaudeAgentSDK::Client.open(options: both) { |_client| nil } }
            .to raise_error(ClaudeAgentSDK::CLINotFoundError)
        end

        expect(notified).to eq([:on_error])
        expect(created_spans.map(&:name)).to eq(['claude_agent.session'])
        expect(error_span?(created_spans.first)).to be(true)
        expect(created_spans.first).to have_attributes(finished: true, parent_context: context)
        expect(created_spans.first).to have_received(:finish).once
      end

      it 'records the prompt when the CLI dies after the prompt was written and before any InitMessage' do
        incoming = Async::Queue.new
        transport = instance_double(ClaudeAgentSDK::SubprocessCLITransport, connect: true, close: nil, end_input: nil)
        allow(transport).to receive(:write) do |json|
          message = JSON.parse(json, symbolize_names: true)
          case message[:type]
          when 'control_request'
            incoming.enqueue(type: 'control_response',
                             response: { subtype: 'success', request_id: message[:request_id], response: {} })
          when 'user'
            incoming.enqueue(:exit)
          end
        end
        allow(transport).to receive(:read_messages) do |&receive|
          loop do
            frame = incoming.dequeue
            raise ClaudeAgentSDK::ProcessError.new('Command failed', exit_code: 1, stderr: 'boom') if frame == :exit

            receive.call(frame)
          end
        end

        expect { ClaudeAgentSDK.query(prompt: 'hello', options: options, transport: transport) { |_message| nil } }
          .to raise_error(ClaudeAgentSDK::ProcessError, /exit code: 1/)

        expect(created_spans.map(&:name)).to eq(['claude_agent.session'])
        expect(error_span?(created_spans.first)).to be(true)
        expect(created_spans.first.attributes).to include('input.value' => 'hello')
        expect(created_spans.first).to have_received(:finish).once
      end
    end
  end
end
