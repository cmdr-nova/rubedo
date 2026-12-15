//// Daemon-owned Photon attachment staging: chunked writes, offset and size
//// bounds, SHA-256 inspection, filename validation, symlink refusal, and
//// stale file pruning.
////
//// Defects: chunk appends corrupting bytes or accepting out-of-order offsets,
//// upload IDs allowing path traversal, symlinks inside the staging root
//// leaking outside files, filenames permitting separators, control bytes, or
//// >255 UTF-8 bytes, or abandoned uploads surviving past the 15-minute TTL.
//// `staging` owns filesystem operations directly, so a disposable scratch
//// directory in process is the cheapest tier.

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_ext_photon/staging
import albedo_file
import albedo_file/info
import albedo_property
import albedo_protect
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import qcheck

pub fn chunked_staging_round_trips_arbitrary_part_sequences_test() -> Nil {
  let part_gen =
    qcheck.map(qcheck.non_empty_string(), fn(s) { bit_array.from_string(s) })
  use parts <- albedo_property.run(
    30,
    albedo_property.sequence([#(1, part_gen)], 1, 6),
  )
  use root <- with_staging_root
  let #(upload_id, total) =
    list.fold(parts, #(None, <<>>), fn(acc, chunk) {
      let #(current_id, prefix) = acc
      let offset = bit_array.byte_size(prefix)
      let assert Ok(next_id) =
        staging.stage_chunk(root, current_id, offset, chunk)
      case current_id {
        Some(prev) -> next_id |> should.equal(prev)
        None -> Nil
      }
      #(Some(next_id), bit_array.append(prefix, chunk))
    })
  let assert Some(id) = upload_id
  assert staging.valid_upload_id(id)
  let assert Ok(staged) = staging.inspect(root, id)
  staged.size |> should.equal(bit_array.byte_size(total))
  staged.sha256 |> should.equal(digest.sha256(total) |> digest.hex)

  staging.delete(root, id)
  let assert Error(_) = staging.inspect(root, id)
  Nil
}

pub fn staging_rejects_bad_offsets_sizes_ids_and_symlinks_test() -> Nil {
  use root <- with_staging_root
  // Empty chunk, negative offset, non-zero initial offset, over 25 MiB.
  let assert Error(_) = staging.stage_chunk(root, None, 0, <<>>)
  let assert Error(_) = staging.stage_chunk(root, None, -1, <<"a":utf8>>)
  let assert Error(_) = staging.stage_chunk(root, None, 1, <<"a":utf8>>)
  let assert Error(_) =
    staging.stage_chunk(root, None, staging.max_attachment_bytes, <<"a":utf8>>)

  // Offset mismatch on append.
  let assert Ok(upload_id) = staging.stage_chunk(root, None, 0, <<"abc":utf8>>)
  let assert Error(_) =
    staging.stage_chunk(root, Some(upload_id), 2, <<"d":utf8>>)
  let assert Error(_) =
    staging.stage_chunk(root, Some(upload_id), 4, <<"d":utf8>>)

  // Invalid upload IDs (traversal, uppercase, wrong length) and unknown ID.
  let assert Error(_) =
    staging.stage_chunk(root, Some("../escape"), 0, <<"x":utf8>>)
  let assert Error(_) =
    staging.stage_chunk(root, Some("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"), 0, <<
      "x":utf8,
    >>)
  let assert Error(_) =
    staging.stage_chunk(root, Some("0123456789abcdef0123456789abcdef"), 0, <<
      "x":utf8,
    >>)
  let assert Error(_) = staging.inspect(root, "../escape")
  let assert Error(_) =
    staging.inspect(root, "0123456789abcdef0123456789abcdef")

  // Symlink placed inside staging root must be refused on both append and inspect.
  let target = albedo_file.join(root, "outside-target")
  let assert Ok(Nil) = albedo_file.write(target, <<"secret":utf8>>)
  let link_id = "fedcba9876543210fedcba9876543210"
  let assert Ok(Nil) =
    albedo_file.make_symlink(target, albedo_file.join(root, link_id))
  let assert Error(_) =
    staging.stage_chunk(root, Some(link_id), 6, <<"x":utf8>>)
  let assert Error(_) = staging.inspect(root, link_id)
  Nil
}

pub fn stale_files_are_pruned_on_new_upload_test() -> Nil {
  use root <- with_staging_root
  let assert Ok(stale_id) =
    staging.stage_chunk_at(root, None, 0, <<"old":utf8>>, 1000)
  let stale_path = albedo_file.join(root, stale_id)
  let assert Ok(file) = info.read_link(stale_path)

  // Advance clock past the 15-minute TTL so the next upload prunes the stale file.
  let assert Ok(fresh_id) =
    staging.stage_chunk_at(root, None, 0, <<"new":utf8>>, file.mtime + 901)
  let assert Error(info.Missing) = info.read_link(stale_path)
  let assert Ok(_) = staging.inspect(root, fresh_id)
  Nil
}

pub fn valid_filename_matches_plain_name_contract_test() -> Nil {
  staging.valid_filename("résumé 2026.png")
  |> should.equal(Ok("résumé 2026.png"))
  let assert Error(_) = staging.valid_filename("")
  let assert Error(_) = staging.valid_filename("   ")
  let assert Error(_) = staging.valid_filename(".")
  let assert Error(_) = staging.valid_filename("..")
  let assert Error(_) = staging.valid_filename(string.repeat("a", 256))
  let assert Ok(_) = staging.valid_filename(string.repeat("a", 255))

  use raw <- albedo_property.run(60, qcheck.string())
  let has_bad_cp =
    string.to_utf_codepoints(raw)
    |> list.any(fn(cp) {
      let code = string.utf_codepoint_to_int(cp)
      code < 32 || code == 127 || code == 47 || code == 92
    })
  let expected_ok =
    string.trim(raw) != ""
    && raw != "."
    && raw != ".."
    && string.code_unit_size(raw) <= 255
    && !has_bad_cp
  case staging.valid_filename(raw), expected_ok {
    Ok(accepted), True -> accepted |> should.equal(raw)
    Error(_), False -> Nil
    other, _ -> panic as string.inspect(#("filename mismatch", raw, other))
  }
}

fn with_staging_root(body: fn(String) -> Nil) -> Nil {
  let root = "/tmp/albedo-photon-staging-" <> ids.random_hex(8)
  albedo_protect.finally(run: fn() { body(root) }, after: fn() {
    let _ = albedo_file.delete_tree(root)
    Nil
  })
}
