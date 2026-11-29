module Drip
  # Marks an instance method on a class or struct that includes `Drip` for
  # declarative sliding-window rate limiting and throttling.
  #
  # Supported options:
  # - `allow`: Maximum number of allowed requests in the window (default: `10`).
  # - `per`: Sliding window duration (default: `1.second`). Accepts native `Time::Span`,
  #   numbers (milliseconds), or strings (`"1s"`, `"500ms"`).
  # - `wait`: Maximum wait / throttle budget (default: `0`). Accepts `Time::Span`, numbers, or strings.
  # - `count`: Token cost per call (default: `1`).
  # - `key`: Key expression:
  #   - An interpolated or static string: `key: "user:#{id}"`
  #   - A proc literal matching method arguments: `key: ->(id : String) { "user:#{id}" }`
  #   - A symbol of an instance method: `key: :rate_limit_key`
  #   - If omitted, defaults to `"ClassName#method_name"` (or `"ClassName#method_name:{arg1, arg2}"` when arguments exist).
  # - `fallback`: Fallback method symbol (0 or 1 arg) or proc invoked when rate limit is exceeded.
  # - `on`: Named tuple of lifecycle hooks, e.g. `on: {limited: :on_limited, throttled: :on_throttled}`.
  # - `on_limited`: Top-level callback symbol (0, 1, or 2 args) or proc invoked when rate limited.
  # - `on_throttled`: Top-level callback symbol (0, 1, or 2 args) or proc invoked when throttled.
  #
  # ```
  # class ApiClient
  #   include Drip
  #
  #   @[Drip::Limit(
  #     allow: 5,
  #     per: 1.second,
  #     wait: 200.milliseconds,
  #     key: "api:#{id}",
  #     fallback: :rate_limited_fallback,
  #     on: {limited: :alert_limited, throttled: :log_throttled}
  #   )]
  #   def fetch_data(id : String) : String
  #     # ...
  #   end
  #
  #   def rate_limited_fallback(error : Drip::RateLimitError) : String
  #     "fallback"
  #   end
  #
  #   def alert_limited(error : Drip::RateLimitError, key : String)
  #   end
  #
  #   def log_throttled(wait : Time::Span, key : String)
  #   end
  # end
  # ```
  annotation Limit
  end

  macro included
    {% verbatim do %}
      macro finished
        {% for method in @type.methods %}
          {% if ann = method.annotation(::Drip::Limit) %}
            {% if method.abstract? %}
              {% raise "cannot wrap abstract method #{@type}##{method.name}" %}
            {% end %}

            {% captured_block = method.block_arg && method.block_arg.internal_name.stringify != "" %}
            {% if captured_block && !method.block_arg.restriction %}
              {% raise "cannot wrap #{@type}##{method.name}: give the captured block parameter a type or use an anonymous `&` block" %}
            {% end %}

            {% allow_opt = ann[:allow] != nil ? ann[:allow] : 10 %}
            {% per_opt = ann[:per] != nil ? ann[:per] : 1000 %}
            {% wait_opt = ann[:wait] != nil ? ann[:wait] : 0 %}
            {% count_opt = ann[:count] != nil ? ann[:count] : 1 %}
            {% key_opt = ann[:key] != nil ? ann[:key] : ann[0] %}
            {% fallback_opt = ann[:fallback] %}
            {% on_opt = ann[:on] %}
            {% on_limited_opt = (on_opt && on_opt[:limited]) || ann[:on_limited] %}
            {% on_throttled_opt = (on_opt && on_opt[:throttled]) || ann[:on_throttled] %}
            {% named_args = method.args.reject { |a| a.internal_name.stringify == "" } %}

            {% if method.visibility == :private %}private {% elsif method.visibility == :protected %}protected {% end %}def {{method.name}}(
              {% for argument, index in method.args %}
                {% if method.splat_index && index == method.splat_index %}
                  *{{argument.internal_name}}{% if argument.restriction %} : {{argument.restriction}}{% end %},
                {% else %}
                  {% if argument.name.stringify != argument.internal_name.stringify %}{{argument.name}} {% end %}{{argument.internal_name}}{% if argument.restriction %} : {{argument.restriction}}{% end %}{% if argument.default_value %} = {{argument.default_value}}{% end %},
                {% end %}
              {% end %}
              {% if method.double_splat %}**{{method.double_splat.internal_name}}{% if method.double_splat.restriction %} : {{method.double_splat.restriction}}{% end %},{% end %}
              {% if captured_block %}&__drip_block : {{method.block_arg.restriction}}{% elsif method.accepts_block? %}&{% end %}
            ){% if !method.return_type.is_a?(Nop) %} : {{method.return_type}}{% end %}
              {% if key_opt.is_a?(ProcLiteral) %}
                {% if key_opt.args.empty? %}
                  __drip_key = ({{key_opt}}).call.to_s
                {% else %}
                  {% proc_call_args = [] of ASTNode %}
                  {% for parg in key_opt.args %}
                    {% match = method.args.find { |m_arg| m_arg.name.stringify == parg.name.stringify || m_arg.internal_name.stringify == parg.name.stringify } %}
                    {% if match %}
                      {% proc_call_args << match.internal_name %}
                    {% else %}
                      {% proc_call_args << parg.name %}
                    {% end %}
                  {% end %}
                  __drip_key = ({{key_opt}}).call({{proc_call_args.join(", ").id}}).to_s
                {% end %}
              {% elsif key_opt.is_a?(SymbolLiteral) %}
                {% key_sym = key_opt.id %}
                {% if named_args.empty? %}
                  __drip_key = self.{{key_sym}}.to_s
                {% else %}
                  {% key_methods = @type.methods.select { |m| m.name == key_sym } %}
                  {% takes_args = key_methods.empty? || key_methods.any? { |m| m.args.size > 0 || m.splat_index || m.double_splat } %}
                  {% if takes_args %}
                    __drip_key = self.{{key_sym}}(
                      {% for arg in named_args %}
                        {{arg.internal_name}},
                      {% end %}
                    ).to_s
                  {% else %}
                    __drip_key = self.{{key_sym}}.to_s
                  {% end %}
                {% end %}
              {% elsif key_opt != nil %}
                __drip_key = ({{key_opt}}).to_s
              {% else %}
                {% if named_args.empty? %}
                  __drip_key = {{@type.name.stringify}} + "#" + {{method.name.stringify}}
                {% else %}
                  __drip_key = {{@type.name.stringify}} + "#" + {{method.name.stringify}} + ":" + {
                    {% for arg in named_args %}
                      {{arg.internal_name}},
                    {% end %}
                  }.to_s
                {% end %}
              {% end %}

              {% if on_limited_opt %}
                {% if on_limited_opt.is_a?(SymbolLiteral) %}
                  __drip_on_limited = ->(__err : ::Drip::RateLimitError, __k : String) {
                    {% limited_methods = @type.methods.select { |m| m.name == on_limited_opt.id } %}
                    {% takes_two = limited_methods.any? { |m| m.args.size >= 2 || m.splat_index || m.double_splat } %}
                    {% takes_one = limited_methods.any? { |m| m.args.size == 1 } %}
                    {% if takes_two %}
                      self.{{on_limited_opt.id}}(__err, __k)
                    {% elsif takes_one %}
                      self.{{on_limited_opt.id}}(__err)
                    {% else %}
                      self.{{on_limited_opt.id}}
                    {% end %}
                    nil
                  }
                {% elsif on_limited_opt.is_a?(ProcLiteral) %}
                  __drip_on_limited = ->(__err : ::Drip::RateLimitError, __k : String) {
                    {% if on_limited_opt.args.size == 0 %}
                      ({{on_limited_opt}}).call
                    {% elsif on_limited_opt.args.size == 1 %}
                      ({{on_limited_opt}}).call(__err)
                    {% else %}
                      ({{on_limited_opt}}).call(__err, __k)
                    {% end %}
                    nil
                  }
                {% else %}
                  __drip_on_limited = ->(__err : ::Drip::RateLimitError, __k : String) {
                    ({{on_limited_opt}}).call(__err, __k)
                    nil
                  }
                {% end %}
              {% else %}
                __drip_on_limited = nil
              {% end %}

              {% if on_throttled_opt %}
                {% if on_throttled_opt.is_a?(SymbolLiteral) %}
                  __drip_on_throttled = ->(__wait : Time::Span, __k : String) {
                    {% throttled_methods = @type.methods.select { |m| m.name == on_throttled_opt.id } %}
                    {% takes_two = throttled_methods.any? { |m| m.args.size >= 2 || m.splat_index || m.double_splat } %}
                    {% takes_one = throttled_methods.any? { |m| m.args.size == 1 } %}
                    {% if takes_two %}
                      self.{{on_throttled_opt.id}}(__wait, __k)
                    {% elsif takes_one %}
                      self.{{on_throttled_opt.id}}(__wait)
                    {% else %}
                      self.{{on_throttled_opt.id}}
                    {% end %}
                    nil
                  }
                {% elsif on_throttled_opt.is_a?(ProcLiteral) %}
                  __drip_on_throttled = ->(__wait : Time::Span, __k : String) {
                    {% if on_throttled_opt.args.size == 0 %}
                      ({{on_throttled_opt}}).call
                    {% elsif on_throttled_opt.args.size == 1 %}
                      ({{on_throttled_opt}}).call(__wait)
                    {% else %}
                      ({{on_throttled_opt}}).call(__wait, __k)
                    {% end %}
                    nil
                  }
                {% else %}
                  __drip_on_throttled = ->(__wait : Time::Span, __k : String) {
                    ({{on_throttled_opt}}).call(__wait, __k)
                    nil
                  }
                {% end %}
              {% else %}
                __drip_on_throttled = nil
              {% end %}

              begin
                ::Drip.drip(
                  key: __drip_key,
                  allow: {{allow_opt}},
                  per: {{per_opt}},
                  wait: {{wait_opt}},
                  count: {{count_opt}},
                  on_limited: __drip_on_limited,
                  on_throttled: __drip_on_throttled
                ) do
                  previous_def(
                    {% for argument, index in method.args %}
                      {% if method.splat_index && index == method.splat_index %}
                        {% if argument.internal_name.stringify != "" %}*{{argument.internal_name}},{% end %}
                      {% elsif !(method.splat_index && index > method.splat_index) %}
                        {{argument.internal_name}},
                      {% end %}
                    {% end %}
                    {% if method.double_splat %}**{{method.double_splat.internal_name}},{% end %}
                    {% for argument, index in method.args %}
                      {% if method.splat_index && index > method.splat_index %}
                        {{argument.name}}: {{argument.internal_name}},
                      {% end %}
                    {% end %}
                    {% if captured_block %}&__drip_block{% end %}
                  ){% if method.accepts_block? && !captured_block %} { |*__drip_block_args| yield *__drip_block_args }{% end %}
                end
              rescue __drip_err : ::Drip::RateLimitError
                {% if fallback_opt %}
                  {% if fallback_opt.is_a?(SymbolLiteral) %}
                    {% fallback_methods = @type.methods.select { |m| m.name == fallback_opt.id } %}
                    {% takes_arg = fallback_methods.empty? || fallback_methods.any? { |m| m.args.size > 0 || m.splat_index || m.double_splat } %}
                    {% if takes_arg %}
                      self.{{fallback_opt.id}}(__drip_err)
                    {% else %}
                      self.{{fallback_opt.id}}
                    {% end %}
                  {% elsif fallback_opt.is_a?(ProcLiteral) %}
                    {% if fallback_opt.args.empty? %}
                      ({{fallback_opt}}).call
                    {% else %}
                      ({{fallback_opt}}).call(__drip_err)
                    {% end %}
                  {% else %}
                    ({{fallback_opt}}).call(__drip_err)
                  {% end %}
                {% else %}
                  raise __drip_err
                {% end %}
              end
            end
          {% end %}
        {% end %}
      end
    {% end %}
  end
end
