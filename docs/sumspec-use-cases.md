# SumSpec for E2E Testing and Workflow Design

E2E test design is the strongest next use case for SumSpec. It also fits release policies, rollout decisions, and multi-agent handoffs. In each case, SumSpec describes which events can move a process from one state to another, while the tools that run the process carry out those actions.

| Use case | What SumSpec can describe | What the execution tool handles |
| --- | --- | --- |
| **E2E testing** | Describe a journey as a sequence of events and turn expected states into observable assertions. In TodoMVC, add a todo, complete it, then clear completed items. Check that the row appears, becomes checked, and disappears. | Playwright drives the browser and checks what the user can see. [TodoMVC spec](../example/todomvc.sumspec#L96) · [Playwright assertions](https://playwright.dev/docs/test-assertions) |
| **CI/CD** | Describe which conditions allow a release to advance. For example, require passing checks and approval for the same commit before promoting it to production. Specify what happens if verification fails. | The CI/CD system runs jobs, stores artifacts, and deploys releases. |
| **Kubernetes** | Describe an application's rollout and recovery policy. Keep a release in verification while an application-level health check runs, then promote it or request a rollback based on the result. | Kubernetes controllers reconcile resources and manage the rollout. [Kubernetes Deployments](https://kubernetes.io/docs/concepts/workloads/controllers/deployment/) |
| **Multi-agent work** | Describe how work changes hands. A task can move from `Assigned` to `Submitted` to `Accepted`, with acceptance tied to the reviewed revision. This gives agents and humans a shared definition of done. | An orchestrator starts agents, enforces permissions, and handles concurrent claims and retries. |

SumSpec already has initial states, typed event inputs, guards, and transitions. Its checker validates the specification. A running E2E test verifies that the application behaves as modeled by checking outcomes visible through the browser or API. [Language specification](../spec/spec-v1.md) · [CLI documentation](../README.md#the-sumspec-tool)

## TodoMVC pilot

Start with the existing TodoMVC spec and generate a few Playwright tests before changing the language. Include a normal journey and a case that exercises a guard. Deliberately break the behavior each test covers and check whether it fails for the expected reason.

Use the pilot to see which steps and expected outcomes the spec already provides and which details, such as browser locators or extra assertions, the tests need separately. A gap that recurs across several tests gives a concrete reason to consider extending SumSpec.
