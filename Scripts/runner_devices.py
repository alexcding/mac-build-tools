"""Spare Mac device lifecycle. No device name or ID comes from the client."""
import contextlib
import json
import os
import subprocess as sp
import uuid


class XcodeDevices:
    """Xcode command adapter used by the installed test host only."""
    def __init__(self, env):
        self.env = env

    def __call__(self, *args):
        try:
            return sp.check_output(["/usr/bin/xcrun", "simctl", *args], env=self.env,
                                   timeout=90, text=True, stderr=sp.PIPE).strip()
        except sp.SubprocessError as error:
            raise ValueError(f"Xcode could not {args[0]} the test device.") from error


class Devices:
    def __init__(self, folder, tool):
        self.marker = folder / "pending-device.json"
        self.tool = tool

    def model(self, name, version):
        data = json.loads(self.tool("list", "-j"))
        choices = [item for item in data["devicetypes"] if item["name"] == name]
        if len(choices) != 1:
            raise ValueError("Choose an installed iPhone or iPad model.")
        model = choices[0]["identifier"]
        candidates = [r for r in data["runtimes"] if r.get("isAvailable") and
                      r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
                      and (not version or r["version"] == version)
                      and (not r.get("supportedDeviceTypes") or
                           any(d["identifier"] == model for d in r["supportedDeviceTypes"]))]
        if not candidates:
            raise ValueError("Install a compatible iOS runtime on the test host.")
        return model, max(candidates, key=lambda r: tuple(map(int, r["version"].split("."))))["identifier"]

    def remember(self, label, device):
        tmp = self.marker.with_suffix(".new")
        tmp.write_text(json.dumps([label, device]))
        os.replace(tmp, self.marker)

    def owned(self, label):
        inventory = json.loads(self.tool("list", "devices", "-j"))["devices"]
        return [item["udid"] for devices in inventory.values() for item in devices if item["name"] == label]

    def cleanup(self):
        if not self.marker.exists():
            return
        label, recorded = json.loads(self.marker.read_text())
        prefix = "TestRelay-"
        if not label.startswith(prefix) or str(uuid.UUID(label[len(prefix):])) != label[len(prefix):]:
            raise ValueError("Invalid session record.")
        matches = self.owned(label)
        if matches:
            if len(matches) != 1 or (recorded and recorded != matches[0]):
                raise ValueError("Test device ownership changed. Check the spare Mac.")
            device = matches[0]
            uuid.UUID(device)
            # Shutdown can fail when the test never reached the boot stage.
            with contextlib.suppress(ValueError):
                self.tool("shutdown", device)
            self.tool("delete", device)
            if self.owned(label):
                raise ValueError("The test device still exists. Retry cleanup before another run.")
        elif recorded:
            # Never delete a device renamed outside our session.
            inventory = json.loads(self.tool("list", "devices", "-j"))["devices"]
            if any(d["udid"] == recorded for devices in inventory.values() for d in devices):
                raise ValueError("The test device was renamed. Refusing to delete it.")
        self.marker.unlink()

    @contextlib.contextmanager
    def destination(self, job):
        self.cleanup()
        if not job["ios"]:
            yield None
            return
        model, runtime = self.model(job["ios"], job["os"])
        label = "TestRelay-" + str(uuid.uuid4())
        # Write intent before allocation so a crash in create is recoverable.
        self.remember(label, None)
        try:
            device = self.tool("create", label, model, runtime)
            uuid.UUID(device)
            self.remember(label, device)
            if self.owned(label) != [device]:
                raise ValueError("Could not verify the new test device.")
            yield device
        finally:
            self.cleanup()
