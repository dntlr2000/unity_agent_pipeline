# Unity verification chain v0.6.0 실행 가이드

이 문서는 외부 `$unity-play-verification`과 `$unity-player-verification`을 수정하지 않고 `unity_agent_pipeline`의 EditMode 결과와 새 `$unity-verification-report`를 하나의 acceptance 흐름으로 사용하는 방법을 고정한다.

## 고정 의존성

| 의존성 | 고정값 | 소유권 |
| --- | --- | --- |
| `unity_agent_pipeline` 기준선 | `v0.5.0` 이후 v0.6.0 feature | 이 저장소 |
| Play Verification | `v0.3.0` / `cde10c0dbf1c8042c2d872995bd176538f6a1bdf` | 외부 저장소, 수정 금지 |
| Player Verification | `v0.3.1` / `e28d0a4967a2714f27c3c38d9c1d22ee02165b41` | remote 없는 로컬 고정 저장소, 수정·push 금지 |
| Unity Editor | 정확히 `6000.0.69f1` | 설치된 signed editor |
| Windows Player backend | Mono | v0.6.0 필수 acceptance 조합 |
| 대상 snapshot | ColorGateRush의 승인 당시 dirty 상태 자체 | 원본 수정·commit 금지 |

모든 프로젝트 복제본과 임시 파일은 `E:\CodexTemp`, 로그와 보존 결과는 `E:\CodexValidation\ColorGateRush\v0.6.0`에 둔다. C 드라이브의 Unity 설치 실행 파일은 허용하지만 `projectPath`, 복제본, `logFile` 및 validation artifact는 C 드라이브에 두지 않는다.

## source-only scenario bundle

| 단계 | bundle | scenario ID |
| --- | --- | --- |
| Editor PlayMode | `tests/acceptance/scenarios/ColorGateRush/editor-playmode` | `colorgaterush-editor-play-smoke` |
| Scenario Test Player | `tests/acceptance/scenarios/ColorGateRush/scenario-test-player` | `colorgaterush-test-player-smoke` |
| Instrumented Standalone | `tests/acceptance/scenarios/ColorGateRush/instrumented-standalone` | `colorgaterush-standalone-smoke` |

세 bundle은 외부 verifier가 원본이 아닌 격리 복사본에 주입한다. 모두 `Assets/_Project/Scenes/Main.unity`를 로드하고 공개 `GameManager.Instance`, `CurrentSeed`, `StartRun` seam으로 `manager-ready`, `runner-generated`, `seed-assigned`, `camera-present`를 확인하며 `stage-start` PNG identity를 남긴다. reflection, private-state 접근, OS 입력 자동화 및 PlayerPrefs 상태 의존은 사용하지 않는다.

고정된 외부 assessment의 bundle tree SHA-256은 Editor Play `2358e2fa4979321304b59df661e59458de1ebdd4f2d2e6fdf8d0e0c10eb7fec5`, P2 `20180d77028ea4c552822cc8061ae33cd0a2d8e962a8637fb78b94aa192f9cd2`, P3 `9ce78a68457f2fc7f467fc06636568aa913eb07fb769785c898750870a7b6498`이다. P2 fixture는 첫 실행 튜토리얼이 멈춘 scaled time을 증거 캡처 후 복원해 Test Framework의 PlayerConnection 결과 전송이 정지하지 않도록 한다. `.gitattributes`는 이 fixture tree를 LF로 고정하므로 Windows checkout에서도 identity가 바뀌지 않는다.

## 실행 순서와 중단 게이트

각 단계는 사용자가 해당 Skill을 문자 그대로 명시적으로 호출해야 한다. 한 단계라도 필수 final status가 아니거나 직전 snapshot과 project/Git/Unity identity가 다르면 다음 단계로 진행하지 않는다.

1. `$unity-editmode-verification` → `EDITMODE_VERIFIED`
2. `$unity-play-verification` + Editor bundle → `PLAY_VERIFIED`
3. `$unity-player-verification` + `SCENARIO_TEST_PLAYER`/Mono/P2 bundle → `PLAYER_VERIFIED`
4. `$unity-player-verification` + `INSTRUMENTED_STANDALONE`/Mono/P3 bundle → `PLAYER_VERIFIED`
5. 같은 P3 `BuildRoot`, `PlayerExecutable`, `BuildReceiptPath`를 넘긴 `$unity-player-verification` + `PREBUILT_STANDALONE` → `PLAYER_VERIFIED`
6. 다섯 JSON을 넘긴 `$unity-verification-report` → `CHAIN_VERIFIED`

`PLAYER_LAUNCH_VERIFIED`는 최종 체인에 불충분하다. Prebuilt는 프로젝트 또는 Unity를 다시 입력하지 않고 P3가 보존한 동일 build만 실행한다.

## 명시적 호출 예시

~~~text
$unity-editmode-verification으로 E:\Unity\ColorGateRush의 확정된 EditMode 테스트를 검증해. TEMP와 TMP는 E:\CodexTemp, 산출물은 E:\CodexValidation\ColorGateRush\v0.6.0\editmode만 사용해.

$unity-play-verification으로 E:\Unity\ColorGateRush를 tests/acceptance/scenarios/ColorGateRush/editor-playmode bundle과 exact Unity 6000.0.69f1로 검증해. 복제본과 임시는 E:\CodexTemp, 산출물은 E:\CodexValidation\ColorGateRush\v0.6.0\play만 사용해.

$unity-player-verification을 SCENARIO_TEST_PLAYER, Mono, tests/acceptance/scenarios/ColorGateRush/scenario-test-player bundle로 명시적으로 실행해. 복제본과 임시는 E:\CodexTemp, 산출물은 E:\CodexValidation\ColorGateRush\v0.6.0\p2만 사용해.

$unity-player-verification을 INSTRUMENTED_STANDALONE, Mono, tests/acceptance/scenarios/ColorGateRush/instrumented-standalone bundle로 명시적으로 실행해. retained build와 모든 산출물은 E:\CodexValidation\ColorGateRush\v0.6.0\p3 아래에 보존해.

$unity-player-verification을 PREBUILT_STANDALONE으로 명시적으로 실행해. 직전 P3 JSON의 정확한 BuildRoot, PlayerExecutable, BuildReceiptPath만 사용하고 프로젝트나 Unity를 다시 입력하거나 빌드하지 마.

$unity-verification-report로 위 다섯 결과 JSON을 E:\Unity\ColorGateRush의 하나의 체인으로 집계해. 산출물은 E:\CodexValidation\ColorGateRush\v0.6.0\report에 저장해.
~~~

실제 실행 전에 각 Skill의 `SKILL.md`를 우선하며 임의 인자, 임의 Unity/Player 옵션 또는 우회 플래그를 추가하지 않는다.

## 보존과 공개

원시 JSON, Doctor JSON, receipt, logs, screenshots 및 retained build는 `E:\CodexValidation\ColorGateRush\v0.6.0`에 유지하고 Git에 넣지 않는다. 공개 acceptance 문서는 사용자명과 절대 로컬 경로를 익명화하고 각 증거의 SHA-256만 기록한다.

## 의도적으로 남긴 후속 범위

- Windows IL2CPP
- 다른 OS와 build target
- 실제 입력 장치
- 장시간 runtime soak
- 성능·메모리 기준
- 네트워크·플랫폼 서비스
- 출시 준비 및 배포 검증
