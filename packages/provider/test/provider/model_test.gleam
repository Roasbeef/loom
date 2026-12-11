import provider/model

pub fn role_to_string_test() {
  assert model.role_to_string(model.Main) == "main"
  assert model.role_to_string(model.Subagent) == "subagent"
  assert model.role_to_string(model.Plan) == "plan"
  assert model.role_to_string(model.Summarize) == "summarize"
  assert model.role_to_string(model.Vision) == "vision"
  assert model.role_to_string(model.Custom("critic")) == "custom:critic"
}

pub fn persistent_support_is_exact_by_model_and_dialect_test() {
  assert model.supports_persistent("gpt-6.3-astra", "openai-responses")
  assert model.supports_persistent("gpt-6.3-astra", "codex-subscription")
  assert !model.supports_persistent("gpt-6.3", "openai-responses")
  assert !model.supports_persistent("gpt-6.3-astra", "openai-completions")
}
