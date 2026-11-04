//// GitHub Copilot's catalog: models.dev's `github-copilot` namespace for
//// limits and efforts, and the account's own /models list for what it may pick.
//// It answers only for the Copilot API, or a base url a Copilot profile names,
//// so a shared model id elsewhere stays another catalog's to describe.

import albedo/harness/extension
import albedo/harness/extensions/models/extension as models
import albedo/harness/settings
import gleam/bool
import gleam/option.{type Option, None, Some}

pub const provider_name = "github-copilot"

pub fn catalog() -> extension.ModelCatalog {
  extension.ModelCatalog(lookup, list_models, None)
}

fn lookup(id: String, at: Option(String)) -> Option(extension.ModelInfo) {
  use url <- option.then(at)
  use found <- option.then(models.lookup_provider(provider_name, id))
  use <- bool.guard(!native_serves(settings.home(), url), None)
  Some(
    extension.ModelInfo(
      ..found,
      provider: provider_name,
      endpoint: Some(url),
      environment: ["GITHUB_TOKEN"],
    ),
  )
}

/// The models the signed-in account may pick that can call tools, or
/// models.dev's list until the API answers.
fn list_models(
  provider: String,
  endpoint: Option(String),
) -> extension.Listing {
  use <- bool.guard(provider != provider_name, extension.Unlisted)
  let home = settings.home()
  let url = option.unwrap(endpoint, "")
  let fallback = models.list(provider_name, None)
  case native_listing(home, url) {
    Ok(key) ->
      extension.Remote(key, fn() { native_models(home, url) }, fallback)
    Error(Nil) -> extension.Local(fallback)
  }
}

@external(erlang, "albedo_github_copilot", "models")
fn native_models(home: String, endpoint: String) -> Result(List(String), String)

@external(erlang, "albedo_github_copilot", "listing")
fn native_listing(home: String, endpoint: String) -> Result(String, Nil)

@external(erlang, "albedo_github_copilot", "serves")
fn native_serves(home: String, endpoint: String) -> Bool
