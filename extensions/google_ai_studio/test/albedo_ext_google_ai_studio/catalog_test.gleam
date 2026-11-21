//// The Developer API's model listing, read page by page. The defects: a
//// model that cannot generate content offered in the picker, a duplicate
//// or unsorted list, a page dropped or read twice, a cursor cycle or an
//// endless chain followed past the page limit, a refused key or a broken
//// page taken as an empty catalog, and the key sent without its header.
//// A fake `get` serves generated pages; the oracle walks them by the rules
//// in `catalog.list_pages`'s documentation.

import albedo_ext_google_ai_studio/catalog
import albedo_property
import gleam/bit_array
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

const endpoint = "https://generativelanguage.googleapis.com/v1beta"

const key = "AIza-test-key"

type Row {
  Row(name: String, generates: Bool)
}

type Page {
  Page(status: Int, broken: Bool, rows: List(Row), next: Option(String))
}

pub fn listing_follows_the_pages_test() -> Nil {
  use pages <- albedo_property.run(300, pages())
  let got = catalog.list_pages(serve(pages), endpoint, key)
  case expected(pages) {
    Some(ids) -> {
      assert got == Ok(ids)
    }
    None ->
      case got {
        Error(_) -> Nil
        Ok(ids) -> panic as { "expected a refusal, got " <> string.inspect(ids) }
      }
  }
}

/// The IDs the pages list, or `None` when the listing must fail.
fn expected(pages: List(Page)) -> Option(List(String)) {
  walk(pages, 0, [], 1, [])
}

fn walk(
  pages: List(Page),
  index: Int,
  requested: List(String),
  fetched: Int,
  ids: List(String),
) -> Option(List(String)) {
  let assert Ok(page) = list.drop(pages, index) |> list.first
  case page.status, page.broken {
    200, False -> {
      let ids =
        list.append(
          ids,
          list.filter_map(page.rows, fn(row) {
            case row.generates, row.name {
              False, _ | _, "" | _, "models/" -> Error(Nil)
              True, "models/" <> id -> Ok(id)
              True, id -> Ok(id)
            }
          }),
        )
      case page.next {
        None | Some("") ->
          case list.unique(list.sort(ids, string.compare)) {
            [] -> None
            ids -> Some(ids)
          }
        Some(token) ->
          case list.contains(requested, token) || fetched >= 5 {
            True -> None
            False ->
              walk(
                pages,
                page_index(token),
                [token, ..requested],
                fetched + 1,
                ids,
              )
          }
      }
    }
    _, _ -> None
  }
}

fn serve(pages: List(Page)) -> catalog.Get {
  fn(url, headers) {
    assert list.contains(headers, #("x-goog-api-key", key))
    let assert True =
      string.starts_with(url, endpoint <> "/models?pageSize=1000")
      as url
    let index = case string.split(url, "pageToken=") {
      [_, token] -> page_index(token)
      _ -> 0
    }
    let assert Ok(page) = list.drop(pages, index) |> list.first
    let body = case page.broken {
      True -> "{\"models\": [{\"name\": "
      False -> encode(page)
    }
    Ok(#(page.status, bit_array.from_string(body)))
  }
}

fn page_index(token: String) -> Int {
  let assert Ok(index) = int.parse(string.drop_start(token, 1))
  index
}

fn encode(page: Page) -> String {
  json.object([
    #(
      "models",
      json.array(page.rows, fn(row) {
        json.object([
          #("name", json.string(row.name)),
          #(
            "supportedGenerationMethods",
            json.array(
              case row.generates {
                True -> ["countTokens", "generateContent"]
                False -> ["embedContent"]
              },
              json.string,
            ),
          ),
        ])
      }),
    ),
    ..case page.next {
      Some(token) -> [#("nextPageToken", json.string(token))]
      None -> []
    }
  ])
  |> json.to_string
}

/// One to seven pages. Page `i` points at page `i + 1`, or ends the listing,
/// or points back at a page already read, so cycles and long chains occur.
fn pages() -> Generator(List(Page)) {
  use count <- qcheck.bind(qcheck.bounded_int(1, 7))
  use drafts <- qcheck.map(qcheck.fixed_length_list_from(page(), count))
  list.index_map(drafts, fn(draft, index) {
    let #(page, link) = draft
    let next = case index == count - 1, link {
      True, 0 -> None
      True, _ -> Some("")
      False, 0 | False, 1 | False, 2 -> Some("p" <> int.to_string(index + 1))
      False, 3 -> None
      False, _ -> Some("p" <> int.to_string(int.max(1, index)))
    }
    Page(..page, next:)
  })
}

fn page() -> Generator(#(Page, Int)) {
  use status <- qcheck.bind(
    qcheck.from_weighted_generators(#(20, qcheck.return(200)), [
      #(1, qcheck.return(401)),
      #(1, qcheck.return(500)),
    ]),
  )
  use broken <- qcheck.bind(
    qcheck.from_weighted_generators(#(20, qcheck.return(False)), [
      #(1, qcheck.return(True)),
    ]),
  )
  use rows <- qcheck.bind(qcheck.generic_list(row(), qcheck.bounded_int(0, 4)))
  use link <- qcheck.map(qcheck.bounded_int(0, 4))
  #(Page(status, broken, rows, None), link)
}

fn row() -> Generator(Row) {
  use id <- qcheck.bind(qcheck.bounded_int(0, 5))
  use form <- qcheck.bind(qcheck.bounded_int(0, 5))
  use generates <- qcheck.map(qcheck.bool())
  let id = "gemini-" <> int.to_string(id)
  let name = case form {
    0 -> ""
    1 -> "models/"
    2 -> id
    _ -> "models/" <> id
  }
  Row(name, generates)
}
