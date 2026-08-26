# Unity Verification Report 0.1.0

`$unity-verification-report`는 이미 생성된 다섯 검증 결과를 실행 없이 하나의 fail-closed 체인으로 결합하는 읽기 전용 전역 Skill이다. Unity, Unity Hub, Player, 프로젝트 스크립트, 다른 Skill 또는 외부 저장소 코드를 실행하지 않는다.

## 명시적 호출 계약

`skills/codex/unity-verification-report/agents/openai.yaml`의 `policy.allow_implicit_invocation`은 `false`다. 사용자는 Unity 프로젝트 루트에서 `$unity-verification-report`를 문자 그대로 명시하고 다섯 결과 JSON의 정확한 경로를 제공해야 한다.

~~~text
$unity-verification-report로 현재 프로젝트의 EditMode, PlayMode, Scenario Test Player, Instrumented Standalone, Prebuilt 결과를 하나의 체인으로 집계해.
~~~

결과가 없거나 오래됐을 때 Report가 Doctor, Unity 또는 다른 검증 Skill을 대신 실행하지 않는다. 입력 누락은 `CHAIN_BLOCKED`, 서로 다른 승인 스냅샷은 `CHAIN_SNAPSHOT_MISMATCH`로 남는다.

## 입력과 실행

~~~powershell
$report = "$HOME\.agents\skills\unity-verification-report\scripts\invoke-unity-verification-report.ps1"

powershell.exe -NoProfile -ExecutionPolicy Bypass -File $report `
  -ProjectRoot (Get-Location).Path `
  -EditModeResultPath "<editmode-result.json>" `
  -PlayResultPath "<play-result.json>" `
  -ScenarioTestPlayerResultPath "<scenario-test-player-result.json>" `
  -InstrumentedStandaloneResultPath "<instrumented-standalone-result.json>" `
  -PrebuiltStandaloneResultPath "<prebuilt-standalone-result.json>" `
  -ArtifactsRoot "E:\CodexValidation\ColorGateRush\v0.6.0\report" `
  -Pretty
~~~

`ProjectRoot`의 기본값은 현재 디렉터리다. `ArtifactsRoot`를 생략하면 `%TEMP%\uvr`를 사용하지만 이 저장소의 검증에서는 `TEMP`와 `TMP`를 `E:\CodexTemp`로 지정하고 결과는 `E:\CodexValidation` 아래에 보존한다. stdout에는 JSON 하나만 쓰며 구조화 진단은 stderr로 분리한다.

## 고정된 입력 계약

| 단계 | 필수 계약 |
| --- | --- |
| EditMode | schema 1.0.0, verifier 0.1.0, `EDITMODE_VERIFIED` |
| Editor PlayMode | schema 1.0.0, component/verifier 0.3.0, `SCENARIO_OVERLAY`, `PLAY_VERIFIED` |
| Scenario Test Player | schema 1.0.0, component/verifier 0.3.1, `SCENARIO_TEST_PLAYER`, Mono, `PLAYER_VERIFIED` |
| Instrumented Standalone | schema 1.0.0, component/verifier 0.3.1, `INSTRUMENTED_STANDALONE`, Mono, `PLAYER_VERIFIED` |
| Prebuilt Standalone | schema 1.0.0, component/verifier 0.3.1, `PREBUILT_STANDALONE`, receipt-backed `PLAYER_VERIFIED` |
| Doctor | schema 1.1.0, scanner 0.2.1, computed project fingerprint, 차단 없는 완료 상태 |

vendored schema의 원본 저장소, revision, 경로와 SHA-256은 `skills/codex/unity-verification-report/schemas/provenance.json`에 고정되어 있다. Report는 런타임에 외부 저장소나 다른 Skill 내부 schema를 import하지 않는다.

Play/Player 단계는 scenario ID뿐 아니라 외부 verifier canonicalization으로 계산한 reviewed bundle tree SHA-256도 정확히 요구한다. Editor Play는 `2358e2fa...b7fec5`, Scenario Test Player는 `20180d77...192f9cd2`, Instrumented와 Prebuilt는 같은 Standalone bundle `9ce78a68...7b6498`에 바인딩된다.

## 동일 체인 판정

`CHAIN_VERIFIED`는 다음 조건을 모두 요구한다.

- 네 source-backed 결과의 정규화된 프로젝트 루트, Doctor tree SHA-256, directory/file count가 동일하다.
- Doctor의 Git top-level, branch, detached HEAD, HEAD commit, dirty state 및 전체 changed-path 집합이 동일하다.
- Unity exact version `6000.0.69f1`, executable 경로와 SHA-256, file/product version, Authenticode 상태, signer subject 및 certificate thumbprint가 동일하다.
- 각 단계의 필수 verification scope가 모두 `VERIFIED_SUCCESS`이고 failure/blocker가 없다.
- Instrumented 결과가 가리키는 receipt의 실제 bytes, build root의 현재 full-tree SHA-256 및 executable bytes를 다시 계산할 수 있다.
- Prebuilt 결과가 같은 receipt, build root, tree SHA-256 및 executable SHA-256에 정확히 바인딩된다.
- 모든 source-backed 결과에서 원본 copy-set과 Git metadata가 `UNCHANGED`다.

PNG는 존재, nonzero length 및 결과에 기록된 identity 근거만 보존한다. Report는 이미지 의미를 해석해 성공을 올리거나 내리지 않는다.

## 종료 상태와 우선순위

판정 우선순위는 다음과 같이 고정된다.

~~~text
ORIGINAL_PROJECT_CHANGED
  > CHAIN_SNAPSHOT_MISMATCH
  > CHAIN_FAILED
  > CHAIN_BLOCKED
  > CHAIN_VERIFIED
~~~

| 상태 | 의미 |
| --- | --- |
| `ORIGINAL_PROJECT_CHANGED` | 한 source 단계가 원본 콘텐츠 또는 허용되지 않은 Git metadata 변경을 보고함 |
| `CHAIN_SNAPSHOT_MISMATCH` | project/Git/Unity/receipt/tree/executable identity가 하나의 체인으로 결합되지 않음 |
| `CHAIN_FAILED` | schema-valid 단계가 구체적인 compile/test/build/scenario/crash 실패를 보고함 |
| `CHAIN_BLOCKED` | 필요한 파일, schema, hash, scope 또는 완료 증거가 없음 |
| `CHAIN_VERIFIED` | 모든 단계와 cross-stage binding에 완전한 양성 증거가 있음 |

## 안전 범위와 제한

Report는 프로젝트 내부에 파일을 만들지 않고 reparse point를 따라가지 않는다. 원시 결과, Doctor JSON, receipt와 Report 사본은 외부 session에만 저장한다. 자동 수정, 재실행, package 설치, screenshot 의미 판정 또는 성공 추정은 없다.

`CHAIN_VERIFIED`가 주장하는 범위는 Script Compilation, selected EditMode tests, Editor PlayMode scenario, Windows Mono Scenario Test Player, Windows Mono Instrumented Standalone 및 동일 build의 receipt-backed Prebuilt scenario뿐이다. 게임 전체 정상, 성능, 장시간 안정성, 실제 입력 장치, IL2CPP, 다른 OS나 출시 준비 상태는 포함하지 않는다.

## 회귀 테스트

~~~powershell
$env:TEMP = 'E:\CodexTemp'
$env:TMP = 'E:\CodexTemp'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\acceptance\scenarios\run-tests.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\unity-verification-report\run-tests.ps1
~~~

테스트는 실제 Unity나 Player를 실행하지 않는다.
