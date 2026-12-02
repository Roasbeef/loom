//// The `[insights]` table: the default is off, the two spellings decode, and
//// every other value is refused at startup with a message. Nothing here reads
//// the environment.

import client/catalog
import client/insights_settings.{DevelopmentOff, DevelopmentOn, Settings}
import gleam/dict
import gleam/list
import gleam/string
import tom

fn parsed(text: String) -> dict.Dict(String, tom.Toml) {
  let assert Ok(document) = tom.parse(text) as "the document parses"
  document
}

pub fn a_file_without_the_table_is_off_test() {
  assert insights_settings.defaults == Settings(DevelopmentOff)
  assert insights_settings.from_document(dict.new())
    == Ok(insights_settings.defaults)
  assert insights_settings.from_document(parsed("[jev]\nmodel = \"x\"\n"))
    == Ok(insights_settings.defaults)
}

pub fn an_empty_table_is_off_test() {
  assert insights_settings.from_document(parsed("[insights]\n"))
    == Ok(Settings(DevelopmentOff))
}

pub fn on_and_off_decode_test() {
  assert insights_settings.from_document(parsed(
      "[insights]\ndevelopment = \"on\"\n",
    ))
    == Ok(Settings(DevelopmentOn))
  assert insights_settings.from_document(parsed(
      "[insights]\ndevelopment = \"off\"\n",
    ))
    == Ok(Settings(DevelopmentOff))
}

pub fn every_other_value_is_refused_with_the_message_test() {
  list.each(
    [
      "development = \"On\"",
      "development = \"OFF\"",
      "development = \"ON\"",
      "development = \" on\"",
      "development = \"on \"",
      "development = \"\"",
      "development = \"yes\"",
      "development = 1",
      "development = 0",
      "development = true",
      "development = [\"on\"]",
    ],
    fn(line) {
      let assert Error(message) =
        insights_settings.from_document(parsed("[insights]\n" <> line <> "\n"))
        as line
      assert message == "insights.development must be \"off\" or \"on\""
    },
  )
}

pub fn an_unknown_key_or_a_non_table_is_refused_test() {
  let assert Error(message) =
    insights_settings.from_document(parsed(
      "[insights]\ndevelopement = \"on\"\n",
    ))
  assert string.contains(message, "unknown key `developement` in [insights]")
  assert insights_settings.from_document(parsed("insights = \"on\"\n"))
    == Error("insights must be an [insights] table")
}

pub fn the_catalog_accepts_the_table_at_the_top_level_test() {
  let text =
    "[models.base]
dialect = \"anthropic\"
api_key_env = \"INSIGHTS_TEST_KEY\"
model_id = \"base-model\"
context_window = 1000
max_output_tokens = 100
[roles]
main = [\"base\"]
[insights]
development = \"on\"
"
  let assert Ok(#(_, document)) = catalog.parse_with_document(text)
  assert insights_settings.from_document(document)
    == Ok(Settings(DevelopmentOn))
}

pub fn a_daemon_config_before_the_file_is_read_has_development_off_test() {
  assert insights_settings.defaults.development == DevelopmentOff
}
