using System.Collections;
using ColorGateRush;
using UnityEngine;
using UnityPlayerVerification;

namespace UnityVerificationAcceptance.ColorGateRush
{
    /// <summary>Exercises the public ColorGateRush start-run seam inside an instrumented Standalone Player.</summary>
    public sealed class ColorGateRushStandaloneScenario : IPlayerVerificationScenario
    {
        /// <summary>Loads the main Scene, starts one run, and emits the exact manifest-owned runtime evidence.</summary>
        public IEnumerator Execute(PlayerVerificationContext context)
        {
            yield return context.LoadScene("Assets/_Project/Scenes/Main.unity");
            yield return context.WaitUntil(() => GameManager.Instance != null, 15f);

            var manager = GameManager.Instance;
            context.RecordAssertion("manager-ready", manager != null, "The main Scene initialized GameManager.Instance.");
            manager.StartRun(manager.CurrentSeed);
            yield return context.WaitFrames(3);

            var runner = Object.FindFirstObjectByType<LaneRunnerController>();
            var generator = Object.FindFirstObjectByType<LevelGenerator>();
            context.RecordAssertion("runner-generated", runner != null, "StartRun generated a LaneRunnerController.");
            context.RecordAssertion("seed-assigned", generator != null && generator.LastReport != null && manager.CurrentSeed == generator.LastReport.Seed, "The manager and generated level report expose the same active stage seed.");
            context.RecordAssertion("camera-present", Camera.main != null, "The generated run exposes a Main Camera.");
            yield return context.CapturePng("stage-start");
        }
    }
}
