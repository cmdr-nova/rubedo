//// ChatGPT request shaping. The shared codec owns ordinary Responses encoding.

import albedo/openai_api
import albedo/openai_api/cost
import albedo/openai_api/request as shared
import albedo/openai_api/stream
import albedo/openai_api/types
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

pub fn stream(
  client: types.Client,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  case client.policy {
    types.Codex(_, session) ->
      openai_api.stream_encoded(
        client,
        request,
        fn(protocol, request) { encode(session, protocol, request) },
        stream.reducer_with(client.protocol, cost.none),
        on_event,
      )
    _ -> Error(types.InvalidRequest("Codex client required"))
  }
}

pub fn encode(
  session: String,
  protocol: types.Protocol,
  request: types.Request,
) -> Result(StringTree, types.Error) {
  use fields <- result.try(case protocol {
    types.ChatCompletions -> shared.fields(protocol, request)
    types.Responses -> responses_fields(session, request)
  })
  let fields = case request.tools {
    [] -> fields
    tools ->
      list.key_set(
        fields,
        "tools",
        json.array(tools, fn(tool) {
          let fields = [
            #("name", json.string(tool.name)),
            #("description", json.string(tool.description)),
            #("parameters", tool.parameters),
            #("strict", json.null()),
          ]
          json.object(case protocol {
            types.Responses -> [#("type", json.string("function")), ..fields]
            types.ChatCompletions -> [
              #("type", json.string("function")),
              #("function", json.object(fields)),
            ]
          })
        }),
      )
  }
  Ok(json.to_string_tree(json.object(fields)))
}

fn responses_fields(
  session: String,
  request: types.Request,
) -> Result(List(#(String, json.Json)), types.Error) {
  // Encode the real history once, after inserting the developer context. It
  // follows shared instructions so the common prompt keeps its cache prefix.
  let #(instructions, developer) = case types.split_instructions(request) {
    Some(#(shared, context)) -> #(
      Some(shared),
      Some(string.trim_start(context)),
    )
    None -> #(request.instructions, None)
  }
  use _ <- result.try(shared.validate(request))
  use fields <- result.try(shared.fields(
    types.Responses,
    types.Request(..request, input: [], tools: [], instructions:),
  ))
  use inputs <- result.try(shared.inputs(types.Responses, request.input))
  let inputs = case developer {
    None -> inputs
    Some(context) -> [
      json.object([
        #("role", json.string("developer")),
        #("content", json.string(context)),
      ]),
      ..inputs
    ]
  }
  let fields =
    fields
    |> list.filter(fn(field) {
      !list.contains(
        [
          "max_output_tokens",
          "temperature",
          "top_p",
          "tool_choice",
          "parallel_tool_calls",
          "text",
          "reasoning",
        ],
        field.0,
      )
    })
    |> list.key_set("input", json.preprocessed_array(inputs))
  let options = request.options
  let text = case options.format {
    None -> [#("verbosity", json.string("low"))]
    Some(format) -> [
      #("format", shared.response_format(types.Responses, format)),
      #("verbosity", json.string("low")),
    ]
  }
  let fields = [
    #(
      "tool_choice",
      shared.tool_choice(
        types.Responses,
        option.unwrap(options.tool_choice, types.AutoTool),
      ),
    ),
    #(
      "parallel_tool_calls",
      json.bool(option.unwrap(options.parallel_tool_calls, True)),
    ),
    #("text", json.object(text)),
    #(
      "reasoning",
      json.object([
        #("effort", json.string(option.unwrap(options.effort, "medium"))),
        #("summary", json.string("auto")),
      ]),
    ),
    #("prompt_cache_key", json.string(session)),
    ..fields
  ]
  Ok(case options.cyber_access {
    Some("daybreak_blue") -> [
      #(
        "access_programs",
        json.object([#("cyber", json.string("daybreak_blue"))]),
      ),
      ..fields
    ]
    _ -> fields
  })
}
