"""A sealed build's extension cache is keyed on every application in it.

The cache holds the installed extensions' declarations, and their functions
name the code of the module that made each one by checksum. Most of them are
the SDK's, which lives in the albedo_sdk application, not albedo's. A change
to albedo_sdk alone changes the build identity and cache key together.
The seal keys the cache on every application, and a cache an earlier seal left
behind is not read. Only a sealed tree shows this: a daemon scenario boots a
build that was sealed once.
"""

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test"))
import beams  # noqa: E402

# Every function in a term, through tuples, lists and maps.
FUNCTIONS = (
    "Walk = fun Walk(T) when is_function(T) -> [T];"
    " Walk(T) when is_tuple(T) -> Walk(tuple_to_list(T));"
    " Walk(T) when is_list(T) -> lists:flatmap(Walk, T);"
    " Walk(T) when is_map(T) -> Walk(maps:to_list(T));"
    " Walk(_) -> [] end,"
)


class ExtensionCacheSealTest(unittest.TestCase):
    def setUp(self) -> None:
        self.out = Path(tempfile.mkdtemp(prefix="cache-seal-"))
        self.addCleanup(shutil.rmtree, self.out)
        found = [
            app for app in beams.applications().iterdir() if (app / "ebin").is_dir()
        ]
        self.assertIn("albedo_sdk", [app.name for app in found])
        for app in found:
            target = self.out / app.name
            if app.name == "albedo":
                # The seal writes its sidecars here, beside albedo's trees.
                target.mkdir()
                for tree in ("ebin", "priv"):
                    if (app / tree).is_dir():
                        (target / tree).symlink_to((app / tree).resolve())
            elif app.name == "albedo_sdk":
                # A copy of the SDK's code that this test changes.
                shutil.copytree(app / "ebin", target / "ebin")
            else:
                target.symlink_to(app.resolve())
        self.albedo = self.out / "albedo"

    def vm(self, expression: str) -> None:
        ebins = sorted(str(path) for path in self.out.glob("*/ebin"))
        result = subprocess.run(
            ["erl", "+S", "2:2", "-noshell", "-pa", *ebins]
            + ["-eval", expression + ' io:put_chars(<<"ok">>), halt().'],
            capture_output=True,
            text=True,
            timeout=120,
        )
        self.assertEqual(
            (result.returncode, result.stdout[-2:]),
            (0, "ok"),
            result.stdout + result.stderr,
        )

    def seal(self) -> tuple[str, str]:
        """The build digest and the cache key a seal wrote."""
        return self.seal_digest(), (self.albedo / ".extensions-key").read_text()

    def seal_digest(self) -> str:
        self.vm(
            "{ok, _} = application:ensure_all_started(crypto),"
            " {ok, nil} = 'albedo@lifecycle@build_identity':seal_build("
            f"<<{json.dumps(str(self.albedo))}/utf8>>),"
        )
        return (self.albedo / ".build-digest-v2").read_text()

    def test_a_sealed_build_boots_from_its_cache_and_its_functions_run(self) -> None:
        self.seal()
        self.vm(
            FUNCTIONS + " {ok, Cached} = 'albedo@composition@extension_cache':load(),"
            " Cached = 'albedo@composition@extensions':defaults(),"
            # The same declarations the constructors make now, functions and
            # all, so each names code this build has.
            " Cached = 'albedo@composition@extensions':declared(),"
            " Local = [F || F <- Walk(Cached),"
            "   erlang:fun_info(F, type) =:= {type, local}],"
            " true = lists:all(fun(F) ->"
            "   {module, M} = erlang:fun_info(F, module),"
            "   {new_uniq, Uniq} = erlang:fun_info(F, new_uniq),"
            "   {module, M} = code:ensure_loaded(M),"
            "   Uniq =:= M:module_info(md5)"
            " end, Local),"
            # Each settings check the SDK's settings.declaration made runs.
            " Checks = [F || F <- Local,"
            "   erlang:fun_info(F, module) =:= {module, 'albedo_sdk@settings'},"
            "   erlang:fun_info(F, name) =:= {name, '-declaration/1-anonymous-0-'}],"
            " true = Checks =/= [],"
            " true = lists:all(fun(F) -> case F(#{}) of"
            "   {ok, nil} -> true; {error, _} -> true end end, Checks),"
        )

    def test_a_sealed_build_boots_from_its_cache_through_the_code_snapshot(
        self,
    ) -> None:
        # The daemon copies its mutable applications into code-cache before
        # it reads its extension declarations, so the copy must carry the
        # sealed cache and its key, or a sealed build that is not a pinned
        # Nix store path constructs every declaration again. A description
        # marked inside the cache shows which one was read.
        self.seal()
        cache = self.albedo / ".extensions.etf"
        mark = "declared by the sealed extension cache"
        self.vm(
            f"{{ok, Bytes}} = file:read_file({json.dumps(str(cache))}),"
            " {Key, {config, Extensions, Defaults}} = binary_to_term(Bytes),"
            ' Marked = [case element(2, E) of <<"view">> ->'
            f" setelement(3, E, <<{json.dumps(mark)}>>);"
            " _ -> E end || E <- Extensions],"
            f" ok = file:write_file({json.dumps(str(cache))},"
            " term_to_binary({Key, {config, Marked, Defaults}})),"
        )
        home = self.out / "home"
        home.mkdir()
        key_file = json.dumps(str(home / "code-cache/albedo/.extensions-key"))
        self.vm(
            'os:unsetenv("ALBEDO_PRELOAD"),'
            " nil = 'albedo@lifecycle@boot_code':prepare("
            f"<<{json.dumps(str(home))}/utf8>>),"
            f" {{ok, _}} = file:read_file({key_file}),"
            " {ok, {config, Loaded, _}} ="
            " 'albedo@composition@extension_cache':load(),"
            f" [<<{json.dumps(mark)}>>] ="
            ' [element(3, E) || E <- Loaded, element(2, E) =:= <<"view">>],'
            " Albedo = code:lib_dir(albedo),"
            f" true = lists:prefix({json.dumps(str(home))}, Albedo),"
        )

    def test_a_changed_dependency_leaves_the_old_cache_unread(self) -> None:
        digest, key = self.seal()
        stale = (self.albedo / ".extensions.etf").read_bytes()
        # The SDK changes and albedo's own application does not.
        app = self.out / "albedo_sdk" / "ebin" / "albedo_sdk.app"
        app.write_text(app.read_text() + "%% rebuilt\n")
        resealed, rekeyed = self.seal()
        self.assertNotEqual(resealed, digest)
        self.assertNotEqual(rekeyed, key)
        # A cache the earlier seal wrote, left beside the new key.
        (self.albedo / ".extensions.etf").write_bytes(stale)
        self.vm(
            "{error, nil} = 'albedo@composition@extension_cache':load(),"
            " Declared = 'albedo@composition@extensions':declared(),"
            " Declared = 'albedo@composition@extensions':defaults(),"
        )

    def test_a_seal_that_writes_no_cache_removes_the_old_one(self) -> None:
        self.seal()
        # An application whose files cannot be read, so the seal cannot key
        # a cache. Albedo's own application still reads.
        unreadable = self.out / "unreadable" / "ebin" / "unreadable.beam"
        unreadable.parent.mkdir(parents=True)
        unreadable.write_bytes(b"")
        unreadable.chmod(0)
        self.vm(
            "{ok, _} = application:ensure_all_started(crypto),"
            ' {error, <<"unreadable_build">>} ='
            " 'albedo@lifecycle@build_identity':seal_build("
            f"<<{json.dumps(str(self.albedo))}/utf8>>),"
        )
        self.assertFalse((self.albedo / ".build-digest-v2").exists())
        self.assertFalse((self.albedo / ".extensions.etf").exists())
        self.assertFalse((self.albedo / ".extensions-key").exists())


if __name__ == "__main__":
    unittest.main()
