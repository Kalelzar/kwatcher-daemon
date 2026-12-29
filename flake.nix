{
  description = "Stores what kwatcher's clients report, and shows it";

  inputs = {
    # The framework, at the same commit as the submodule vendor/kwatcher, which
    # is for plain `zig build` (nix/README.md there).
    kwatcher.url = "git+ssh://git@git.kalelzar.xyz/kalelzar/kwatcher.git?exportIgnore=1&ref=v2";
  };

  outputs = { self, kwatcher }: kwatcher.lib.mkKwApp {
    inherit self;
    name = "kwatcher-daemon";
    description = "Stores what kwatcher's clients report, and shows it";
    buildFlags = [ ];
    withUiFlags = [ ];
  };
}
