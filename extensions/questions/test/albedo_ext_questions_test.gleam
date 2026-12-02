import albedo_ext_questions/types.{type Question, OptionItem, Question}
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import gleeunit/should

pub fn main() -> Nil {
  gleeunit.main()
}

fn sample_questions() -> List(Question) {
  let assert Ok(qs) =
    types.validate_questions([
      Question(
        id: "auth",
        label: "Auth",
        question: "Which auth flow?",
        options: [
          OptionItem("Device code", "Works headless"),
          OptionItem("Local callback", "Browser redirect"),
        ],
        multi: False,
        recommended: [0, 99],
        placeholder: "",
      ),
      Question(
        id: "scopes",
        label: "Scopes",
        question: "Which scopes?",
        options: [
          OptionItem("Read sessions", ""),
          OptionItem("Manage webhooks", ""),
        ],
        multi: True,
        recommended: [0, 1],
        placeholder: "",
      ),
      Question(
        id: "",
        label: "",
        question: "Extra notes?",
        options: [],
        multi: False,
        recommended: [],
        placeholder: "optional",
      ),
    ])
  qs
}

pub fn validate_questions_defaults_and_bounds_test() -> Nil {
  let qs = sample_questions()
  let assert [q1, _q2, q3] = qs
  // Out-of-range recommendation dropped; single-select keeps at most one.
  q1.recommended |> should.equal([0])
  // Auto-generated id and label for omitted fields.
  q3.id |> should.equal("q3")
  q3.label |> should.equal("q3")

  // Empty questions rejected.
  types.validate_questions([]) |> should.be_error

  // Duplicate ids rejected.
  let _ =
    types.validate_questions([
      Question("dup", "A", "First?", [], False, [], ""),
      Question("dup", "B", "Second?", [], False, [], ""),
    ])
    |> should.be_error
  Nil
}

pub fn normalize_answers_supports_labels_indices_custom_and_blank_test() -> Nil {
  let qs = sample_questions()
  let raw_json =
    "{\"auth\": \"device code\", \"scopes\": [0, \"deploy:preview\"]}"
  let assert Ok(raw_dyn) = json.parse(raw_json, decode.dynamic)
  let assert Ok(answers) = types.normalize_answers(qs, raw_dyn)

  let assert Ok(auth) = dict.get(answers, "auth")
  auth.selected |> should.equal(["Device code"])
  auth.indices |> should.equal([0])
  auth.custom |> should.equal("")
  auth.skipped |> should.be_false

  let assert Ok(scopes) = dict.get(answers, "scopes")
  scopes.selected |> should.equal(["Read sessions"])
  scopes.indices |> should.equal([0])
  scopes.custom |> should.equal("deploy:preview")
  scopes.skipped |> should.be_false

  // Omitted question q3 is recorded cleanly as skipped/blank.
  let assert Ok(notes) = dict.get(answers, "q3")
  notes.skipped |> should.be_true
  types.answer_summary(notes) |> should.equal(None)

  // Typed values JSON exposes str, list[str], and null.
  let values_str = json.to_string(types.values_to_json(qs, answers))
  string.contains(values_str, "\"auth\":\"Device code\"") |> should.be_true
  string.contains(
    values_str,
    "\"scopes\":[\"Read sessions\",\"deploy:preview\"]",
  )
  |> should.be_true
  string.contains(values_str, "\"q3\":null") |> should.be_true
}

pub fn normalize_answers_structured_object_and_unknown_id_test() -> Nil {
  let qs = sample_questions()
  let raw_json =
    "{\"auth\": {\"selected\": [], \"custom\": \"PKCE fallback\"}, \"q3\": \"keep it fast\"}"
  let assert Ok(raw_dyn) = json.parse(raw_json, decode.dynamic)
  let assert Ok(answers) = types.normalize_answers(qs, raw_dyn)

  let assert Ok(auth) = dict.get(answers, "auth")
  auth.selected |> should.equal([])
  auth.custom |> should.equal("PKCE fallback")
  auth.skipped |> should.be_false
  types.answer_summary(auth) |> should.equal(Some("PKCE fallback"))

  let assert Ok(notes) = dict.get(answers, "q3")
  notes.custom |> should.equal("keep it fast")
  notes.skipped |> should.be_false

  // Unknown question id is rejected.
  let assert Ok(bad_dyn) = json.parse("{\"nope\": \"x\"}", decode.dynamic)
  let _ = types.normalize_answers(qs, bad_dyn) |> should.be_error
  Nil
}

pub fn parse_questions_accepts_string_options_and_scalar_recommended_test() -> Nil {
  let raw_json =
    "[{\"question\":\"Pick one\",\"options\":[\"Alpha\",\"Beta\"],\"recommended\":1}]"
  let assert Ok(raw_dyn) = json.parse(raw_json, decode.dynamic)
  let assert Ok([q]) = types.parse_questions(raw_dyn)
  q.id |> should.equal("q1")
  q.recommended |> should.equal([1])
  q.options
  |> should.equal([OptionItem("Alpha", ""), OptionItem("Beta", "")])
}
