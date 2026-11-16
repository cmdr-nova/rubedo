import albedo/openai_api/chat
import albedo/openai_api/responses
import albedo_model as types
import albedo_model/cost
import albedo_model_stream.{type Reducer}
import albedo_sse as sse
import gleam/option.{type Option}
import gleam/result

pub opaque type State {
  Responses(responses.State)
  ChatCompletions(chat.State)
}

/// The OpenAI protocols end only on an explicit terminal event.
pub fn reducer(protocol: types.Protocol) -> Reducer {
  reducer_with(protocol, cost.none)
}

/// `reducer` for a route whose frames name a price. `reader` finds the price
/// that the route keeps.
pub fn reducer_with(protocol: types.Protocol, reader: cost.Reader) -> Reducer {
  albedo_model_stream.wrap(new_with(protocol, reader), step, fn(_) {
    Error(types.UnexpectedEnd)
  })
}

fn step(
  state: State,
  data: String,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  feed(state, sse.Event("", data))
}

/// A stream for a route that names no price.
pub fn new(protocol: types.Protocol) -> State {
  new_with(protocol, cost.none)
}

pub fn new_with(protocol: types.Protocol, reader: cost.Reader) -> State {
  case protocol {
    types.Responses -> Responses(responses.new(reader))
    types.ChatCompletions -> ChatCompletions(chat.new(reader))
  }
}

pub fn feed(
  state: State,
  event: sse.Event,
) -> Result(#(State, List(types.Event), Option(types.Turn)), types.Error) {
  case state {
    Responses(s) -> {
      use #(next, events, turn) <- result.map(responses.feed(s, event.data))
      #(Responses(next), events, turn)
    }
    ChatCompletions(s) -> {
      use #(next, events, turn) <- result.map(chat.feed(s, event.data))
      #(ChatCompletions(next), events, turn)
    }
  }
}
