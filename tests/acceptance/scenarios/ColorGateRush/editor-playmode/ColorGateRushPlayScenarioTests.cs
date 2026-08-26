using System.Collections;
using ColorGateRush;
using NUnit.Framework;
using UnityEngine;
using UnityEngine.TestTools;
using UnityPlayVerification;

namespace UnityVerificationAcceptance.ColorGateRush
{
    /// <summary>Exercises the public ColorGateRush start-run seam in an isolated Editor PlayMode copy.</summary>
    public sealed class ColorGateRushPlayScenario : IPlayVerificationScenario
    {
        public string ScenarioId => "colorgaterush-editor-play-smoke";

        /// <summary>Loads the main Scene, starts one run, and records bounded state and frame evidence.</summary>
        public IEnumerator Execute(PlayVerificationContext context)
        {
            yield return context.LoadScene("Assets/_Project/Scenes/Main.unity");
            yield return context.WaitUntil(
                () => GameManager.Instance != null,
                15f,
                "manager-ready",
                "The main Scene initialized GameManager.Instance.");

            var manager = GameManager.Instance;
            manager.StartRun(manager.CurrentSeed);
            yield return context.WaitFrames(3);

            var runner = Object.FindFirstObjectByType<LaneRunnerController>();
            var generator = Object.FindFirstObjectByType<LevelGenerator>();
            context.Assert("runner-generated", runner != null, "StartRun generated a LaneRunnerController.");
            context.Assert("seed-assigned", generator != null && generator.LastReport != null && manager.CurrentSeed == generator.LastReport.Seed, "The manager and generated level report expose the same active stage seed.");
            context.Assert("camera-present", Camera.main != null, "The generated run exposes a Main Camera.");
            yield return context.Capture("stage-start");
        }
    }

    /// <summary>Exposes the reviewed ColorGateRush scenario to Unity Test Framework discovery.</summary>
    public sealed class ColorGateRushPlayScenarioTests
    {
        /// <summary>Runs the scenario through the verifier-owned receipt-producing harness.</summary>
        [UnityTest]
        public IEnumerator RunScenario()
        {
            yield return PlayVerificationScenarioRunner.Run(new ColorGateRushPlayScenario());
        }
    }
}
