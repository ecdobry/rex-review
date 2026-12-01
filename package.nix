{
  lib,
  stdenvNoCC,
  python3,
}:

stdenvNoCC.mkDerivation {
  pname = "rex-review";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./extension
      ./host/rex_review_host.py
      ./review.lua
    ];
  };

  # patchShebangs points the host's `#!/usr/bin/env python3` at this Python.
  buildInputs = [ python3 ];

  installPhase = ''
    runHook preInstall

    install -Dm755 host/rex_review_host.py $out/bin/rex-review-host
    install -Dm644 review.lua $out/share/rex-review/review.lua
    cp -r extension $out/share/rex-review/extension

    runHook postInstall
  '';

  meta = {
    description = "Open GitHub pull requests from Chrome in Rex review tabs";
    license = lib.licenses.mit;
    mainProgram = "rex-review-host";
  };
}
