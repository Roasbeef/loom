//// The submit decoder the project page's one-field forms share. A form is drawn
//// with exactly one named field, so anything else in the event is forged and
//// refuses it.

import gleam/dynamic/decode

/// A submit as the message that carries the one field `name`. Any other field,
/// a repeated one or a missing one refuses the event.
///
/// ## Examples
///
/// ```gleam
/// // event.on("submit", form_fields.one("request", Requested))
/// ```
pub fn one(
  name: String,
  make: fn(String) -> message,
) -> decode.Decoder(message) {
  use fields <- decode.subfield(["detail", "formData"], decode.list(pair()))

  // The form has exactly this one field.
  case fields {
    [#(found, text)] if found == name -> decode.success(make(text))
    _ -> decode.failure(make(""), "one field form")
  }
}

/// One entry of the form data, a name and a text.
fn pair() -> decode.Decoder(#(String, String)) {
  use name <- decode.field(0, decode.string)
  use value <- decode.field(1, decode.string)
  decode.success(#(name, value))
}
