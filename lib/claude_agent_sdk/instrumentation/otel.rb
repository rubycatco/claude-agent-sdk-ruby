# frozen_string_literal: true

require 'json'
require_relative '../observer'

module ClaudeAgentSDK
  module Instrumentation
    # OpenTelemetry observer that emits spans for Claude Agent SDK messages.
    #
    # Span attributes follow the Langfuse and OpenInference conventions, plus a
    # subset of the OTel gen_ai.* attributes. docs/observability.md lists every
    # attribute and says where they differ from the OTel GenAI semantic
    # conventions.
    #
    # Requires the `opentelemetry-api` gem at runtime. Users must configure
    # `opentelemetry-sdk` and an exporter (e.g., `opentelemetry-exporter-otlp`)
    # themselves before creating this observer.
    #
    # @example With Langfuse via OTLP
    #   require 'opentelemetry/sdk'
    #   require 'opentelemetry/exporter/otlp'
    #   require 'claude_agent_sdk/instrumentation'
    #
    #   OpenTelemetry::SDK.configure do |c|
    #     c.service_name = 'my-app'
    #     c.add_span_processor(
    #       OpenTelemetry::SDK::Trace::Export::BatchSpanProcessor.new(
    #         OpenTelemetry::Exporter::OTLP::Exporter.new(
    #           endpoint: 'https://cloud.langfuse.com/api/public/otel/v1/traces',
    #           headers: { 'Authorization' => "Basic #{auth}" }
    #         )
    #       )
    #     )
    #   end
    #
    #   observer = ClaudeAgentSDK::Instrumentation::OTelObserver.new
    #   options = ClaudeAgentSDK::ClaudeAgentOptions.new(observers: [observer])
    #   ClaudeAgentSDK.query(prompt: "Hello", options: options) { |msg| ... }
    class OTelObserver # rubocop:disable Metrics/ClassLength -- one observer mapping every message type to spans
      include ClaudeAgentSDK::Observer

      TRACER_NAME = 'claude_agent_sdk'
      MAX_ATTRIBUTE_LENGTH = 4096

      # The session span carries the cost of the whole turn, as the CLI priced
      # it. Langfuse adds up the cost of every observation in a trace, and
      # works one out from tokens and model for each generation that states
      # none, which counted the turn a second time. A stated cost of zero
      # keeps it from doing that. The other way round (cost on the generations
      # only) would be too low: they know just the first few output tokens.
      GENERATION_COST_DETAILS = '{"total":0}'
      private_constant :GENERATION_COST_DETAILS

      def initialize(tracer_name: TRACER_NAME, **default_attributes)
        require 'opentelemetry'
        @tracer = OpenTelemetry.tracer_provider.tracer(
          tracer_name,
          defined?(ClaudeAgentSDK::VERSION) ? ClaudeAgentSDK::VERSION : '0.0.0'
        )
        @default_attributes = default_attributes
        @root_span = nil
        @root_context = nil
        @trace_started = false # an InitMessage opened a trace since this observer was created or last closed
        @tool_spans = {} # tool_use_id => span
        @first_user_input = nil # first user prompt of the current trace
        @pending_prompt = nil # prompt that belongs to the NEXT trace (see on_user_prompt)
        @last_assistant_text = nil # capture last assistant text for trace output
        @usage_reported_message_ids = Set.new # API responses whose usage a generation span of this trace carries
        @cost_session_id = nil
        @last_total_cost_usd = nil
      end

      def on_user_prompt(prompt)
        text = prompt.to_s
        return if text.empty?

        if @root_span.nil?
          # Pre-init: buffered for the trace start_trace is about to open.
          # First prompt wins as the trace input.
          @first_user_input ||= text
        elsif @first_user_input.nil?
          # Open trace with no input yet (init arrived before the prompt).
          @first_user_input = text
          @root_span.set_attribute('input.value', truncate(text))
        else
          # The open trace already has its input, so this prompt belongs to
          # the NEXT trace: either the current turn was interrupted (/clear —
          # a superseding init follows with no ResultMessage) or the user
          # queued the next turn mid-stream (its init follows the current
          # ResultMessage). A first-prompt-forever latch here dropped these
          # prompts from the new trace entirely.
          @pending_prompt ||= text
        end
      end

      def on_message(message)
        case message
        when ClaudeAgentSDK::InitMessage
          start_trace(message)
        when ClaudeAgentSDK::AssistantMessage
          handle_assistant(message)
        when ClaudeAgentSDK::UserMessage
          handle_user(message)
        when ClaudeAgentSDK::ResultMessage
          end_trace(message)
        when ClaudeAgentSDK::APIRetryMessage
          record_retry_event(message)
        when ClaudeAgentSDK::RateLimitEvent
          record_rate_limit_event(message)
        when ClaudeAgentSDK::ToolProgressMessage
          record_tool_progress_event(message)
        end
      end

      # With a trace open this is recording-only by design: a Client session
      # can survive an error (the user may rescue one bad message and keep
      # receiving), so finishing here would orphan later spans and break the
      # next turn. Finish ownership stays with end_trace/on_close; start_trace
      # also finishes any dangling span from a previous trace as the
      # never-disconnected backstop.
      #
      # With no trace open, an error that arrives before the session's first
      # InitMessage gets a session span of its own (record_failed_start). Once
      # a trace has run, an error between traces stays unrecorded: the usual
      # one is the ResultError query() raises when the CLI exits non-zero
      # after an error result, and the trace that just ended already reports
      # that failure.
      def on_error(error)
        if @root_span
          record_error(@root_span, error)
        elsif !@trace_started
          record_failed_start(error)
        end
      end

      def on_close
        finish_open_spans
        reset_session_buffers
        # Unlike the per-trace buffers, the pending next-trace prompt survives
        # end_trace/supersede resets by design — but the session is over now,
        # and a reused observer must not leak it into the next session.
        @pending_prompt = nil
        @cost_session_id = nil
        @last_total_cost_usd = nil
        @trace_started = false
      end

      private

      def start_trace(message)
        # A new init without an intervening ResultMessage (e.g. /clear or an
        # interrupted turn) supersedes the current trace; finish it so it is
        # exported instead of leaking as a never-ended span, and reset the
        # buffers so the superseded turn's prompt/output cannot mislabel the
        # new trace. The reset is conditional on an actual supersede — in the
        # normal flow the buffered pre-init prompt belongs to THIS trace.
        # finish_open_spans itself stays unconditional: end_trace nils
        # @root_span but can leave @tool_spans populated.
        superseding = !@root_span.nil?
        finish_open_spans
        reset_session_buffers if superseding
        # A prompt that arrived while the previous trace already had its input
        # was buffered for THIS trace; it wins over a younger post-end prompt
        # because it came first chronologically.
        @first_user_input = @pending_prompt if @pending_prompt
        @pending_prompt = nil
        @trace_started = true

        attrs = session_span_attrs(model: message.model, session_id: message.session_id)

        if message.respond_to?(:claude_code_version) && message.claude_code_version
          attrs['claude_code.version'] = message.claude_code_version
        end
        attrs['claude_code.cwd'] = message.cwd if message.respond_to?(:cwd) && message.cwd
        if message.respond_to?(:permission_mode) && message.permission_mode
          attrs['claude_code.permission_mode'] = message.permission_mode
        end

        @root_span = @tracer.start_span('claude_agent.session', attributes: compact_attrs(attrs))
        @root_context = OpenTelemetry::Trace.context_with_span(@root_span)

        # Apply buffered prompt if on_user_prompt was called before InitMessage arrived
        return unless @first_user_input && !@first_user_input.empty?

        @root_span.set_attribute('input.value', truncate(@first_user_input))
      end

      # The attributes every session span starts with. The model and the
      # session id come from the InitMessage, so the span of a session that
      # failed before sending one (record_failed_start) has neither.
      def session_span_attrs(model: nil, session_id: nil)
        {
          # gen_ai semantic conventions (recognized by Langfuse, Datadog, etc.)
          'gen_ai.system' => 'anthropic',
          'gen_ai.request.model' => model,
          # OpenInference conventions (recognized by Langfuse, Arize)
          'openinference.span.kind' => 'AGENT',
          'llm.model_name' => model,
          'input.mime_type' => 'text/plain',
          'output.mime_type' => 'text/plain',
          # Langfuse: 'agent' type triggers the trace flow diagram (DAG graph)
          'langfuse.observation.type' => 'agent',
          # Session tracking
          'session.id' => session_id
        }.merge(@default_attributes)
      end

      # A session that fails before its first InitMessage (the CLI cannot be
      # found or started, initialize fails or times out, the process dies
      # before its first frame) has no trace to record the error on, so the
      # error gets a session span of its own, with the prompt if one was sent.
      #
      # The span is finished here and never becomes @root_span. query() does
      # call on_close next, but a Client#connect that fails before the
      # handshake never does, and an unfinished span is never exported; with
      # no root span set, a later on_close has nothing to finish a second
      # time. The buffers are reset so that the failed session's prompt cannot
      # label the next trace of a reused observer.
      def record_failed_start(error)
        span = @tracer.start_span('claude_agent.session', attributes: compact_attrs(session_span_attrs))
        span.set_attribute('input.value', truncate(@first_user_input)) if @first_user_input
        record_error(span, error)
        span.finish
        reset_session_buffers
      end

      def record_error(span, error)
        span.record_exception(error)
        span.status = OpenTelemetry::Trace::Status.error(error.message)
      end

      def handle_assistant(message)
        return unless @root_context

        # Extract text content for gen_ai.completion
        text_parts = []
        tool_use_blocks = []

        (message.content || []).each do |block|
          case block
          when ClaudeAgentSDK::TextBlock
            text_parts << block.text
          when ClaudeAgentSDK::ToolUseBlock
            tool_use_blocks << block
          end
        end

        # Track last assistant text for trace output
        combined_text = text_parts.join("\n")
        @last_assistant_text = combined_text unless combined_text.empty?

        # Create generation span
        attrs = {
          'openinference.span.kind' => 'LLM',
          'langfuse.observation.type' => 'generation',
          'langfuse.observation.cost_details' => GENERATION_COST_DETAILS,
          'gen_ai.response.model' => message.model,
          'llm.model_name' => message.model,
          'gen_ai.completion' => truncate(combined_text),
          # OpenInference: Langfuse maps output.value to the Preview Output field
          'output.value' => truncate(combined_text)
        }.merge(generation_usage_attrs(message))

        OpenTelemetry::Context.with_current(@root_context) do
          span = @tracer.start_span('claude_agent.generation', attributes: compact_attrs(attrs))
          span.finish
        end

        # Start tool spans for any ToolUseBlocks
        tool_use_blocks.each { |block| start_tool_span(block) }
      end

      def handle_user(message)
        return unless @root_context

        content = message.content
        return unless content.is_a?(Array)

        content.each do |block|
          case block
          when ClaudeAgentSDK::ToolResultBlock
            end_tool_span(block)
          end
        end
      end

      def end_trace(message) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity -- flat mapping of optional usage/cost fields to span attributes
        return unless @root_span

        usage = message.usage || {}
        input_tokens = usage_value(usage, :input_tokens)
        output_tokens = usage_value(usage, :output_tokens)
        cache_creation_tokens = usage_value(usage, :cache_creation_input_tokens)
        cache_read_tokens = usage_value(usage, :cache_read_input_tokens)
        # OpenInference subset semantics: prompt_details.* break down
        # llm.token_count.prompt, so the prompt count must INCLUDE cache
        # tokens (Anthropic's input_tokens excludes them; OpenInference's own
        # Anthropic instrumentation sums them in). gen_ai.usage.* keys keep
        # the raw exclusive values — Langfuse prices those additively.
        if input_tokens || cache_creation_tokens || cache_read_tokens
          prompt_tokens = (input_tokens || 0) + (cache_creation_tokens || 0) + (cache_read_tokens || 0)
        end
        total_tokens = (prompt_tokens || 0) + (output_tokens || 0) if prompt_tokens || output_tokens

        # Set trace output (last assistant response — shown in Langfuse UI)
        # ResultMessage.result has the final text; fall back to last tracked assistant text
        trace_output = message.result || @last_assistant_text
        cost = cost_since_last_result(message)

        attrs = {
          # gen_ai conventions
          'gen_ai.usage.cost' => cost,
          # OpenInference conventions (Langfuse maps these to usage/cost);
          # prompt includes cache tokens so prompt_details.* are true subsets
          'llm.token_count.prompt' => prompt_tokens,
          'llm.token_count.completion' => output_tokens,
          'llm.token_count.total' => total_tokens,
          # OpenInference prompt-cache breakdown (cache_read/cache_write details)
          'llm.token_count.prompt_details.cache_read' => cache_read_tokens,
          'llm.token_count.prompt_details.cache_write' => cache_creation_tokens,
          'llm.cost.total' => cost,
          # Trace output (Langfuse shows this in the trace detail view)
          'output.value' => truncate(trace_output),
          # Session metadata
          'claude_agent.duration_ms' => message.duration_ms,
          'claude_agent.duration_api_ms' => message.duration_api_ms,
          'claude_agent.num_turns' => message.num_turns,
          'claude_agent.stop_reason' => message.stop_reason
        }.merge(usage_token_attrs(usage))

        @root_span.status = OpenTelemetry::Trace::Status.error(message.stop_reason || 'error') if message.is_error

        @root_span.add_attributes(compact_attrs(attrs))
        # A tool span still open at the ResultMessage means the tool never
        # completed (interrupt/error/denial) — finish it with the trace so a
        # later same-id tool_result cannot mutate a dead-trace span. Buffer
        # reset must come AFTER trace_output consumed @last_assistant_text.
        finish_open_spans
        reset_session_buffers
      end

      # Each init/result pair gets its own span, but total_cost_usd is the
      # session's running total, and a resumed or forked session starts from
      # the spend it continues. The CLI's own count of what it spent since its
      # previous result is therefore used whenever it sends one.
      def cost_since_last_result(message)
        increase = total_cost_increase(message)
        reported_cost(message.model_usage_since_last_result) || increase
      end

      # nil when the CLI did not send the field (2.1.303 does not) or sent
      # something without a readable cost. An empty Hash is a cost of zero.
      def reported_cost(model_usage)
        return unless model_usage.is_a?(Hash)

        costs = model_usage.each_value.map { |usage| usage_value(usage, :costUSD) if usage.is_a?(Hash) }
        costs.sum(0.0) if costs.all?(Numeric)
      end

      # The fallback for a CLI without that field: how much the running total
      # grew since the last result this observer saw. The first result counts
      # in full, resumed spend included, because nothing in the stream says
      # how much of it is old.
      #
      # Keep this baseline across trace resets, not across close. /clear
      # changes the session ID; a decreasing counter also starts a new
      # baseline. Missing costs leave the last known total intact.
      def total_cost_increase(message)
        total = message.total_cost_usd
        return if total.nil?

        previous = @last_total_cost_usd if @cost_session_id == message.session_id
        @cost_session_id = message.session_id
        @last_total_cost_usd = total
        previous && total >= previous ? total - previous : total
      end

      def start_tool_span(block)
        return unless @root_context

        input_json = truncate(safe_json(block.input))
        attrs = {
          'openinference.span.kind' => 'TOOL',
          'langfuse.observation.type' => 'tool',
          'tool.name' => block.name,
          # OpenInference: Langfuse maps these to the Preview Input/Output fields
          'input.value' => input_json,
          'input.mime_type' => 'application/json'
        }

        OpenTelemetry::Context.with_current(@root_context) do
          span = @tracer.start_span("claude_agent.tool.#{block.name}", attributes: compact_attrs(attrs))
          @tool_spans[block.id] = span
        end
      end

      def end_tool_span(block)
        span = @tool_spans.delete(block.tool_use_id)
        return unless span

        # OpenInference: Langfuse maps output.value to the Preview Output field
        value, mime = serialize_tool_output(block.content)
        if value
          span.set_attribute('output.value', truncate(value))
          span.set_attribute('output.mime_type', mime)
        end
        span.status = OpenTelemetry::Trace::Status.error('tool error') if block.is_error
        span.finish
      end

      # Finish any spans still open (unfinished spans are never exported by
      # OTel batch processors) and drop references to them. Tool spans are
      # finished before the root span (children before parent). Idempotent.
      def finish_open_spans
        @tool_spans.each_value(&:finish)
        @tool_spans.clear
        @root_span&.finish
        @root_span = nil
        @root_context = nil
      end

      # Clear per-trace buffers so a reused observer instance (sequential
      # query() calls or multi-turn Client sessions) does not stamp stale
      # input/output onto later traces, and so the message ids remembered by
      # generation_usage_attrs never outlive their trace.
      def reset_session_buffers
        @first_user_input = nil
        @last_assistant_text = nil
        @usage_reported_message_ids.clear
      end

      def record_retry_event(message)
        return unless @root_span

        @root_span.add_event('api_retry', attributes: compact_attrs(
          'attempt' => message.attempt,
          'max_retries' => message.max_retries,
          'retry_delay_ms' => message.retry_delay_ms,
          'error_status' => message.error_status,
          'error' => message.error
        ))
      end

      def record_rate_limit_event(message)
        return unless @root_span

        info = message.rate_limit_info
        attrs = {}
        if info
          attrs['status'] = info.status if info.respond_to?(:status)
          attrs['rate_limit_type'] = info.rate_limit_type if info.respond_to?(:rate_limit_type)
        end
        @root_span.add_event('rate_limit', attributes: compact_attrs(attrs))
      end

      def record_tool_progress_event(message)
        return unless @root_span

        @root_span.add_event('tool_progress', attributes: compact_attrs(
          'tool_name' => message.tool_name,
          'tool_use_id' => message.tool_use_id,
          'elapsed_time_seconds' => message.elapsed_time_seconds
        ))
      end

      # gen_ai.usage.* attributes from a CLI usage hash. Cache tokens are
      # emitted alongside input/output because Anthropic's input_tokens
      # EXCLUDES cached tokens; Langfuse maps every gen_ai.usage.* key into
      # usage details and natively prices cache_read_input_tokens /
      # cache_creation_input_tokens.
      def usage_token_attrs(usage)
        {
          'gen_ai.usage.input_tokens' => usage_value(usage, :input_tokens),
          'gen_ai.usage.output_tokens' => usage_value(usage, :output_tokens),
          'gen_ai.usage.cache_creation_input_tokens' => usage_value(usage, :cache_creation_input_tokens),
          'gen_ai.usage.cache_read_input_tokens' => usage_value(usage, :cache_read_input_tokens)
        }
      end

      # gen_ai.usage.* attributes for one generation span. The CLI sends one
      # assistant frame per content block, and every frame of an API response
      # repeats that response's message id and usage snapshot, so putting the
      # snapshot on every span counted the response's input, cache-read and
      # cache-creation tokens once per block. Only the first span of a message
      # id carries it. A message without an id cannot be grouped and keeps its
      # usage; a frame without usage does not use up its id.
      def generation_usage_attrs(message)
        attrs = compact_attrs(usage_token_attrs(message.usage || {}))
        return attrs if attrs.empty? || message.message_id.nil?

        @usage_reported_message_ids.add?(message.message_id) ? attrs : {}
      end

      # Usage hashes arrive symbol-keyed from the live CLI (symbolize_names:
      # true) and string-keyed from session transcripts.
      def usage_value(usage, key)
        usage[key] || usage[key.to_s]
      end

      # Remove nil values from attributes hash (OTel rejects nil attribute values)
      def compact_attrs(attrs)
        attrs.compact
      end

      def truncate(str)
        return nil unless str

        str.length > MAX_ATTRIBUTE_LENGTH ? str[0...MAX_ATTRIBUTE_LENGTH] : str
      end

      def safe_json(obj)
        JSON.generate(obj)
      rescue StandardError
        obj.to_s
      end

      # Tool result content is a String or an Array of content-block hashes;
      # serialize structured content as JSON, consistent with input.value.
      def serialize_tool_output(content)
        return nil if content.nil?
        return [content, 'text/plain'] if content.is_a?(String)

        [safe_json(content), 'application/json']
      end
    end
  end
end
