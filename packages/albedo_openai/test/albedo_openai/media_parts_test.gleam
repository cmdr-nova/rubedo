//// Each clip type a user attaches, on each protocol: the wire's audio part
//// for a type its `input_audio` takes, a note for any other. The expected
//// shapes come from what the endpoints accepted: Chat Completions names wav
//// and mp3 in `format`, and the ChatGPT Responses backend takes wav, mp3, ogg
//// and mp4 audio as an `audio_url` data url and refused flac and aac.

import albedo_model as types
import albedo_openai/request
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/string_tree

const data = "AAAA"

pub fn each_clip_type_becomes_the_part_its_wire_takes_test() -> Nil {
  use protocol <- list.each([types.Responses, types.ChatCompletions])
  use mime <- list.each(types.gemini_clips)
  let assert Ok(clip) = types.image(mime, data, 0, 0, 3)
  let request =
    types.Request(
      model: "m",
      instructions: None,
      input: [types.UserImage("listen", [clip])],
      tools: [],
      max_output_tokens: None,
      options: types.defaults,
    )
  let assert Ok(body) = request.encode(protocol, request)
  let assert Ok(part) =
    json.parse(string_tree.to_string(body), {
      let list = case protocol {
        types.Responses -> "input"
        types.ChatCompletions -> "messages"
      }
      use messages <- decode.field(
        list,
        decode.list(decode.at(["content"], decode.list(decode.dynamic))),
      )
      let assert [[_text, part]] = messages
      decode.success(part)
    })
  assert part == expected(protocol, mime) as string.inspect(#(protocol, mime))
}

fn expected(protocol: types.Protocol, mime: String) -> Dynamic {
  let encoded = case protocol, mime {
    types.Responses, "audio/wav"
    | types.Responses, "audio/mpeg"
    | types.Responses, "audio/ogg"
    | types.Responses, "audio/mp4"
    ->
      json.object([
        #("type", json.string("input_audio")),
        #("audio_url", json.string("data:" <> mime <> ";base64," <> data)),
      ])
    types.ChatCompletions, "audio/wav" -> chat_audio("wav")
    types.ChatCompletions, "audio/mpeg" -> chat_audio("mp3")
    _, _ ->
      json.object([
        #(
          "type",
          json.string(case protocol {
            types.Responses -> "input_text"
            types.ChatCompletions -> "text"
          }),
        ),
        #("text", json.string("[" <> mime <> " clip omitted: not sent here]")),
      ])
  }
  let assert Ok(value) = json.parse(json.to_string(encoded), decode.dynamic)
  value
}

fn chat_audio(format: String) -> json.Json {
  json.object([
    #("type", json.string("input_audio")),
    #(
      "input_audio",
      json.object([
        #("data", json.string(data)),
        #("format", json.string(format)),
      ]),
    ),
  ])
}
