import json
import pathlib
import tempfile
import unittest

from scripts.verify_synthesis_catalog_sync import verify_catalog_sync


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
KIT_ROOT = REPO_ROOT / "Textream" / "Vendor" / "DanteSynthesisKit"


class TestSynthesisCatalogSync(unittest.TestCase):
    def test_repository_catalog_passes_lockstep_validation(self) -> None:
        errors = verify_catalog_sync(KIT_ROOT)
        self.assertEqual(errors, [])

    def test_detects_revision_drift_between_catalog_and_package_swift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            res = root / "Sources" / "DanteSynthesisKit" / "Resources"
            res.mkdir(parents=True)
            catalog = json.loads(
                (KIT_ROOT / "Sources" / "DanteSynthesisKit" / "Resources" / "SynthesisModelCatalog.json").read_text(
                    encoding="utf-8"
                )
            )
            catalog["fluidAudioFork"]["revision"] = "f" * 40
            (res / "SynthesisModelCatalog.json").write_text(json.dumps(catalog), encoding="utf-8")
            (res / "FluidAudio-Licenses.txt").write_text(
                (KIT_ROOT / "Sources" / "DanteSynthesisKit" / "Resources" / "FluidAudio-Licenses.txt").read_text(
                    encoding="utf-8"
                ),
                encoding="utf-8",
            )
            (root / "Package.swift").write_text((KIT_ROOT / "Package.swift").read_text(encoding="utf-8"), encoding="utf-8")
            (root / "Package@swift-6.2.swift").write_text(
                (KIT_ROOT / "Package@swift-6.2.swift").read_text(encoding="utf-8"), encoding="utf-8"
            )

            errors = verify_catalog_sync(root)
            self.assertTrue(any("does not pin expected FluidAudio revision" in e for e in errors))

    def test_detects_forbidden_gpl_license_in_pack(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            res = root / "Sources" / "DanteSynthesisKit" / "Resources"
            res.mkdir(parents=True)
            catalog = json.loads(
                (KIT_ROOT / "Sources" / "DanteSynthesisKit" / "Resources" / "SynthesisModelCatalog.json").read_text(
                    encoding="utf-8"
                )
            )
            catalog["packs"][0]["licenses"].append({"component": "BadDep", "spdx": "GPL-3.0-only"})
            (res / "SynthesisModelCatalog.json").write_text(json.dumps(catalog), encoding="utf-8")
            (res / "FluidAudio-Licenses.txt").write_text(
                (KIT_ROOT / "Sources" / "DanteSynthesisKit" / "Resources" / "FluidAudio-Licenses.txt").read_text(
                    encoding="utf-8"
                ),
                encoding="utf-8",
            )
            (root / "Package.swift").write_text((KIT_ROOT / "Package.swift").read_text(encoding="utf-8"), encoding="utf-8")
            (root / "Package@swift-6.2.swift").write_text(
                (KIT_ROOT / "Package@swift-6.2.swift").read_text(encoding="utf-8"), encoding="utf-8"
            )

            errors = verify_catalog_sync(root)
            self.assertTrue(any("Forbidden copyleft license" in e for e in errors))


if __name__ == "__main__":
    unittest.main()
