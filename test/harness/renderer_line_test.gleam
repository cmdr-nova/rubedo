//// The renderer's report lines, as the Erlang parser before it read them.
//// Snapcompact and image fitting both stop on a line this misreads.

import albedo/harness/sdk/renderer.{Blank, Image, Unparseable}

pub fn report_lines_test() -> Nil {
  assert renderer.parse_line(<<>>) == Blank
  assert renderer.parse_line(<<"image /tmp/a b/frame.png 10x20">>)
    == Image("/tmp/a b/frame.png", 10, 20)
  // An empty path is still a path token.
  assert renderer.parse_line(<<"image  5x5">>) == Image("", 5, 5)
  // A signed size is an integer, as `binary_to_integer/1` reads it.
  assert renderer.parse_line(<<"image p +3x4">>) == Image("p", 3, 4)
  assert renderer.parse_line(<<"image 10x20">>) == Unparseable
  assert renderer.parse_line(<<"image p 0x5">>) == Unparseable
  assert renderer.parse_line(<<"image p 3x4x5">>) == Unparseable
  assert renderer.parse_line(<<"image p 3by4">>) == Unparseable
  assert renderer.parse_line(<<"frame p 3x4">>) == Unparseable
  assert renderer.parse_line(<<"image p 3x4", 255>>) == Unparseable
}
