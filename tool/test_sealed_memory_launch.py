import copy
import json
from pathlib import Path
import tempfile
import unittest

from diagnostic_provenance import digest, verify_sealed_launch


class SealedLaunchTests(unittest.TestCase):
    def setUp(self):
        base=Path(__file__).resolve().parent.parent/'artifacts'
        self.temp=tempfile.TemporaryDirectory(prefix='sealed-launch-guard-',dir=base)
        self.addCleanup(self.temp.cleanup)
        directory=Path(self.temp.name).resolve()
        assert directory.parent==base
        self.root=directory/'bandu-full-v058-launch-r2'
        self.workspace=directory/'bandu-build-v058-test'
        self.root.mkdir(); self.workspace.mkdir()
        self.entry='lib/full_app_diagnostics_main.dart'
        def write(path,body):
            path.parent.mkdir(parents=True,exist_ok=True);path.write_bytes(body);return digest(path)
        self.bundle={name:write(self.root/'binaries'/name,body) for name,body in
                     [('bandu_reader.exe',b'unit-test-only-no-execution'),('data/app.so',b'fixture-aot'),('flutter_windows.dll',b'fixture-engine')]}
        runtime={name:write(self.root/'sources'/name,b'fixture-source') for name in ['lib/main.dart',self.entry]}
        self.tools={}
        for name in ['scripts/measurement-launch.ps1','scripts/process-memory.ps1','scripts/benchmark-full-app.ps1']:
            self.tools[name]=write(self.workspace/name,b'fixture-sampler')
            write(self.root/'measurement-sources'/name,b'fixture-sampler')
        marker=self.root/'memory-probe-input.json'
        marker.write_text(json.dumps({'synthetic':True,'realRequests':0}),encoding='utf-8')
        original_sha=digest(marker)
        write(self.root/'measurement-inputs/000-memory-probe-input.json',marker.read_bytes())
        self.seal={'entry':self.entry,'sourceOnly':False,'sourceAndBinariesVerified':True,
                   'library':str(self.root),'workspace':str(self.workspace),'markerSha256':original_sha,
                   'files':{**runtime,**{'build/windows/x64/runner/Release/'+k:v for k,v in self.bundle.items()}},
                   'measurementInputsVerified':True,'measurementFiles':self.tools,
                   'measurementInputs':[{'path':str(marker),'sha256':original_sha,'preserved':'measurement-inputs/000-memory-probe-input.json'}]}
        self.sealed_path=directory/'sealed.json'
        self.sealed_path.write_text(json.dumps(self.seal),encoding='utf-8')
        self.launch={'format':'bandu-sealed-memory-launch-v058','entry':self.entry,
                     'library':str(self.root),'workspace':str(self.workspace),
                     'sealedManifestPath':str(self.sealed_path),'sealedManifestSha256':digest(self.sealed_path),
                     'sealedManifestSha256After':digest(self.sealed_path),
                     'processId':42,'executablePath':str(self.root/'binaries/bandu_reader.exe'),
                     'processMainModulePath':str(self.root/'binaries/bandu_reader.exe'),
                     'executableSha256':self.bundle['bandu_reader.exe'],
                     'prelaunchUtcMs':1000,'processObservedUtcMs':1100,'completedUtcMs':9000,
                     'bundleFilesBefore':dict(self.bundle),'bundleFilesAfter':dict(self.bundle),
                     'measurementFilesBefore':dict(self.tools),'measurementFilesAfter':dict(self.tools),
                     'measurementInputsBefore':{str(marker):original_sha},'measurementInputsAfter':{str(marker):original_sha}}
        self.summary={'pid':42,'launchProvenance':self.launch}
        self.raw_path=self.root/'launch-provenance.json'
        self.write_raw()

    def write_raw(self):
        raw=copy.deepcopy(self.launch)
        for name in ['completedUtcMs','sealedManifestSha256After','bundleFilesAfter','measurementFilesAfter','measurementInputsAfter']:
            raw[name]=None
        self.raw_path.write_text(json.dumps(raw),encoding='utf-8')

    def audit(self):
        return verify_sealed_launch(self.summary,self.sealed_path,self.root,self.entry)

    def test_actual_files_and_preprocess_observation_bind_exact_launch(self):
        result=self.audit()
        self.assertEqual(result['processId'],42)
        self.assertEqual(result['bundleFilesVerified'],3)
        self.assertEqual(result['measurementFilesVerified'],3)
        self.assertEqual(result['measurementInputsVerified'],1)

    def test_wrong_pid_module_entry_or_clock_refused_even_with_verified_flags(self):
        for field,value in [('processId',43),('entry','lib/main.dart'),
                            ('processMainModulePath',str(self.workspace)),
                            ('completedUtcMs',1099)]:
            with self.subTest(field=field):
                original=self.launch[field];self.launch[field]=value
                with self.assertRaises(AssertionError):self.audit()
                self.launch[field]=original

    def test_before_after_maps_must_be_complete_not_only_matching_existing_keys(self):
        for field in ['bundleFilesBefore','bundleFilesAfter','measurementFilesBefore',
                      'measurementFilesAfter','measurementInputsBefore','measurementInputsAfter']:
            with self.subTest(field=field):
                original=self.launch[field];self.launch[field]={}
                with self.assertRaises(AssertionError):self.audit()
                self.launch[field]=original

    def test_actual_bundle_modification_or_extra_unsealed_dll_is_refused(self):
        path=self.root/'binaries/data/app.so'
        path.write_bytes(b'changed')
        with self.assertRaises(AssertionError):self.audit()
        path.write_bytes(b'fixture-aot')
        (self.root/'binaries/extra.dll').write_bytes(b'unsealed')
        with self.assertRaises(AssertionError):self.audit()

    def test_workspace_and_preserved_sampler_and_oracle_are_independently_rehashed(self):
        for path in [self.workspace/'scripts/process-memory.ps1',
                     self.root/'measurement-sources/scripts/process-memory.ps1',
                     self.root/'measurement-inputs/000-memory-probe-input.json',
                     self.root/'sources/lib/main.dart']:
            with self.subTest(path=path):
                original=path.read_bytes();path.write_bytes(b'changed')
                with self.assertRaises(AssertionError):self.audit()
                path.write_bytes(original)

    def test_raw_prelaunch_snapshot_cannot_be_forged_by_final_summary(self):
        raw=json.loads(self.raw_path.read_text())
        raw['processId']=99
        self.raw_path.write_text(json.dumps(raw),encoding='utf-8')
        with self.assertRaises(AssertionError):self.audit()
        self.write_raw()
        raw=json.loads(self.raw_path.read_text());raw['completedUtcMs']=9000
        self.raw_path.write_text(json.dumps(raw),encoding='utf-8')
        with self.assertRaises(AssertionError):self.audit()

    def test_changed_seal_or_false_manifest_proof_does_not_pass(self):
        self.sealed_path.write_text(json.dumps({**self.seal,'sourceOnly':True}),encoding='utf-8')
        with self.assertRaises(AssertionError):self.audit()


if __name__=='__main__':unittest.main()
