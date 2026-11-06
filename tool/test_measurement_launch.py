"""Pure PowerShell sampler guards; fake bundle bytes are never executed."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parent.parent
POWERSHELL = shutil.which('pwsh') or shutil.which('powershell')
PREFIX = 'build/windows/x64/runner/Release/'


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def quote(value):
    return "'" + str(value).replace("'", "''") + "'"


@unittest.skipUnless(POWERSHELL, 'PowerShell is required for the Windows-only sampler guards')
class MeasurementLaunchTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='bandu-measurement-launch-')
        self.addCleanup(self.temporary.cleanup)
        self.parent = Path(self.temporary.name)
        self.workspace = self.parent / 'bandu-build-v058-launch-test'
        self.root = self.parent / 'bandu-full-v058-test-r2'
        self.root.mkdir()
        self.marker = self.root / 'memory-probe-input.json'
        self.marker.write_text('{"synthetic":true,"realRequests":0}', encoding='utf-8')
        self.entry = 'lib/full_app_diagnostics_main.dart'
        self.sampler = 'scripts/benchmark-full-app.ps1'
        self.measurements = {}
        for name in ('measurement-launch', 'process-memory', 'benchmark-full-app', 'benchmark-pdfs', 'benchmark-comics'):
            relative = f'scripts/{name}.ps1'
            target = self.workspace / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(SOURCE / relative, target)
            preserved = self.root / 'measurement-sources' / relative
            preserved.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(target, preserved)
            self.measurements[relative] = digest(target)
        self.binaries = {}
        for name in ('bandu_reader.exe', 'flutter_windows.dll', 'data/app.so', 'plugins/local.dll'):
            target = self.root / 'binaries' / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(('synthetic-nonexecutable-' + name).encode())
            self.binaries[PREFIX + name] = digest(target)
        preserved_marker = self.root / 'measurement-inputs/000-memory-probe-input.json'
        preserved_marker.parent.mkdir()
        shutil.copyfile(self.marker, preserved_marker)
        self.seal = self.workspace / 'artifacts/sealed.json'
        self.seal.parent.mkdir()
        self.manifest = dict(sourceOnly=False, sourceAndBinariesVerified=True,
                             measurementInputsVerified=True, entry=self.entry,
                             library=str(self.root), workspace=str(self.workspace),
                             markerSha256=digest(self.marker), files=self.binaries,
                             measurementFiles=self.measurements,
                             measurementInputs=[dict(path=str(self.marker), sha256=digest(self.marker),
                                                     preserved='measurement-inputs/000-memory-probe-input.json')])
        self.save_seal()

    def save_seal(self):
        self.seal.write_text(json.dumps(self.manifest), encoding='utf-8')

    def launch_expression(self, required=True, sealed=True):
        return (f'New-BanduMeasurementLaunch -Root {quote(self.root)} -Entry {quote(self.entry)} '
                f'-Workspace {quote(self.workspace)} -Sampler {quote(self.sampler)} '
                f'-Sealed {quote(self.seal) if sealed else "''"} -RequireSealed ${str(required).lower()}')

    def run_ps(self, body, success=True):
        script = self.parent / 'pure-guard.ps1'
        script.write_text("$ErrorActionPreference='Stop'\n. " + quote(SOURCE / 'scripts/measurement-launch.ps1') +
                          '\n' + body, encoding='utf-8')
        result = subprocess.run([POWERSHELL, '-NoLogo', '-NoProfile', '-NonInteractive', '-File', str(script)],
                                text=True, encoding='utf-8', errors='replace', capture_output=True, check=False)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, 'Invalid fixture was accepted: ' + result.stdout)
        return result

    def test_preflight_and_postflight_actual_hash_maps_round_trip_without_executing_fake_app(self):
        result = self.run_ps(f'''$launch = {self.launch_expression()}
Assert-BanduFreshMeasurement {quote(self.root)}
# Pure producer serialization test: no Start-Process or App is called.
$launch.Provenance.processId = 12345
$launch.Provenance.processMainModulePath = $launch.Application
$launch.Provenance.processObservedUtcMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
Complete-BanduMeasurementLaunch $launch | ConvertTo-Json -Depth 8''')
        value = json.loads(result.stdout)
        self.assertEqual(value['bundleFilesBefore'], value['bundleFilesAfter'])
        self.assertEqual(value['measurementFilesBefore'], value['measurementFilesAfter'])
        self.assertEqual(value['measurementInputsBefore'], value['measurementInputsAfter'])
        self.assertEqual(value['sealedManifestSha256'], digest(self.seal))
        self.assertEqual(value['sealedManifestSha256After'], digest(self.seal))
        self.assertEqual(value['executablePath'], str(self.root / 'binaries/bandu_reader.exe'))
        self.assertNotEqual(value['executablePath'], str(self.workspace / PREFIX / 'bandu_reader.exe'))

    def test_v2_requires_seal_but_legacy_can_omit_it(self):
        self.run_ps(self.launch_expression(sealed=False), success=False)
        self.run_ps('$value = ' + self.launch_expression(required=False, sealed=False) +
                    "\nif ($null -ne $value) { throw 'legacy returned a fake seal' }")

    def test_real_sampler_v2_preflight_rejects_missing_seal_without_starting_any_process(self):
        for kind, marker_name, marker in [
            ('full-app', 'memory-probe-input.json', dict(synthetic=True, realRequests=0, textWorkflowRevision=2,
                 v1CompletionUi=True, expectedSyntheticRequests=2, requireOsForeground=True)),
            ('pdfs', 'pdf-probe-input.json', dict(synthetic=True, realRequests=0, cycles=30, workflowVersion=2)),
            ('comics', 'comic-probe-input.json', dict(synthetic=True, realRequests=0, cycles=30, workflowVersion=2))]:
            with self.subTest(kind=kind):
                (self.root / marker_name).write_text(json.dumps(marker), encoding='utf-8')
                result = self.run_ps(f'& {quote(SOURCE / f"scripts/benchmark-{kind}.ps1")} -LibraryPath {quote(self.root)}', success=False)
                self.assertIn('requires an explicit -Sealed', result.stderr)
                self.assertFalse((self.root / 'stdout.log').exists())
                self.assertFalse((self.root / 'process-memory.csv').exists())

    def test_freshness_rejects_every_old_output_without_changing_bytes(self):
        for name in ('stdout.log', 'stderr.log', 'process-memory.csv', 'process-summary.json', 'stage.json',
                     'error.txt', 'report.json', 'phases.jsonl', 'text-workflow-ready.json',
                     'text-workflow-start.json', 'text-workflow-start-observation.json',
                     'text-workflow-probe.json', 'selective-restore-probe.json', 'v1-ui-cycle-2.json'):
            with self.subTest(name=name):
                path = self.root / name
                path.write_bytes(b'failed-run-evidence')
                self.run_ps(f'Assert-BanduFreshMeasurement {quote(self.root)}', success=False)
                self.assertEqual(path.read_bytes(), b'failed-run-evidence')
                path.unlink()
        for name in ('original-before.json', 'preparation-audit.json', 'reader.sqlite', 'text-workflow-input.json'):
            (self.root / name).write_bytes(b'prelaunch-input')
        self.run_ps(f'Assert-BanduFreshMeasurement {quote(self.root)}')

    def test_rejects_wrong_entry_library_workspace_and_flags(self):
        original = dict(self.manifest)
        for key, value in [('entry', 'lib/pdf_diagnostics_main.dart'), ('library', str(self.workspace)),
                           ('workspace', str(self.root)), ('sourceOnly', True),
                           ('measurementInputsVerified', False), ('sourceAndBinariesVerified', False)]:
            with self.subTest(key=key):
                self.manifest = dict(original, **{key: value}); self.save_seal()
                self.run_ps(self.launch_expression(), success=False)

    def test_detects_extra_missing_or_changed_bundle_bytes(self):
        extra = self.root / 'binaries/extra.dll'; extra.write_bytes(b'extra')
        self.run_ps(self.launch_expression(), success=False); extra.unlink()
        app = self.root / 'binaries/data/app.so'; old = app.read_bytes()
        app.unlink(); self.run_ps(self.launch_expression(), success=False)
        app.write_bytes(old + b'changed'); self.run_ps(self.launch_expression(), success=False)

    def test_current_and_preserved_measurement_bytes_and_marker_are_required(self):
        for path in (self.workspace / self.sampler, self.root / 'measurement-sources' / self.sampler,
                     self.marker, self.root / 'measurement-inputs/000-memory-probe-input.json'):
            with self.subTest(path=path):
                before = path.read_bytes(); path.write_bytes(before + b'changed')
                self.run_ps(self.launch_expression(), success=False); path.write_bytes(before)
        del self.manifest['measurementFiles']['scripts/measurement-launch.ps1']; self.save_seal()
        self.run_ps(self.launch_expression(), success=False)

    def test_postflight_detects_bundle_code_inputs_and_manifest_changes(self):
        for path in (self.root / 'binaries/data/app.so', self.workspace / self.sampler,
                     self.marker, self.seal):
            with self.subTest(path=path):
                before = path.read_bytes()
                self.run_ps(f'''$launch = {self.launch_expression()}
$launch.Provenance.processId = 12345
$launch.Provenance.processMainModulePath = $launch.Application
$launch.Provenance.processObservedUtcMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
[IO.File]::AppendAllText({quote(path)}, 'changed')
Complete-BanduMeasurementLaunch $launch''', success=False)
                path.write_bytes(before)

    def test_observed_process_is_required_and_wrong_os_module_is_rejected(self):
        self.run_ps(f'$launch = {self.launch_expression()}\nComplete-BanduMeasurementLaunch $launch', success=False)
        self.run_ps(f'$launch = {self.launch_expression()}\nSet-BanduMeasurementProcess $launch ([Diagnostics.Process]::GetCurrentProcess())', success=False)

    def test_actual_existing_powershell_module_is_recorded_once_without_starting_an_app(self):
        result = self.run_ps(f'''$current = [Diagnostics.Process]::GetCurrentProcess()
$module = Get-BanduRegularPath $current.MainModule.FileName
$context = [pscustomobject]@{{Root={quote(self.root)};Application=$module;
  Provenance=[ordered]@{{format='pure-existing-process-observation';executableSha256=(Get-BanduFileSha256 $module);
    processId=$null;processMainModulePath=$null;processObservedUtcMs=$null}}}}
Set-BanduMeasurementProcess $context $current
$observation = Join-Path $context.Root 'launch-provenance.json'
$before = Get-BanduFileSha256 $observation
$rejected = $false
try {{ Set-BanduMeasurementProcess $context $current }} catch {{ $rejected=$true }}
if (-not $rejected -or (Get-BanduFileSha256 $observation) -ne $before) {{ throw 'Launch observation was overwritten' }}
Get-Content -LiteralPath $observation -Raw''')
        value = json.loads(result.stdout)
        self.assertGreater(value['processId'], 0)
        self.assertEqual(Path(value['processMainModulePath']).name.lower(), Path(POWERSHELL).name.lower())
        self.assertEqual(value['executableSha256'], digest(Path(value['processMainModulePath'])))

    def test_all_scripts_parse_and_launch_only_after_freshness_and_seal_preflight(self):
        self.run_ps(f'''foreach ($name in @('measurement-launch', 'benchmark-full-app', 'benchmark-pdfs', 'benchmark-comics')) {{
  $tokens=$null; $errors=$null
  $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path {quote(SOURCE / 'scripts')} ($name+'.ps1')), [ref]$tokens, [ref]$errors)
  if ($errors.Count) {{ throw ($errors | Out-String) }}
  if ($name -eq 'measurement-launch' -and $ast.FindAll({{param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-Process'}}, $true).Count) {{ throw 'The helper starts an App' }}
  if ($name -ne 'measurement-launch') {{
    $commands=$ast.FindAll({{param($node) $node -is [Management.Automation.Language.CommandAst]}}, $true)
    $fresh=@($commands | Where-Object {{ $_.GetCommandName() -eq 'Assert-BanduFreshMeasurement' }})
    $seal=@($commands | Where-Object {{ $_.GetCommandName() -eq 'New-BanduMeasurementLaunch' }})
    $start=@($commands | Where-Object {{ $_.GetCommandName() -eq 'Start-Process' }})
    if ($fresh.Count -ne 1 -or $seal.Count -ne 1 -or $start.Count -ne 1 -or $fresh[0].Extent.StartOffset -ge $start[0].Extent.StartOffset -or $seal[0].Extent.StartOffset -ge $start[0].Extent.StartOffset) {{ throw 'Preflight does not precede process creation' }}
  }}
}}''')

    @unittest.skipUnless(__import__('os').name == 'nt', 'Windows NTFS reparse test')
    def test_existing_junction_is_rejected_before_canonicalization(self):
        alias = self.parent / 'alias'
        self.run_ps(f"New-Item -ItemType Junction -Path {quote(alias)} -Target {quote(self.root)} | Out-Null\n"
                    f'Get-BanduRegularPath {quote(alias / "binaries/data/app.so")}', success=False)


if __name__ == '__main__':
    unittest.main()
