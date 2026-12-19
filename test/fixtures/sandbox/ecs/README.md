# ECS response replay

The adapter acceptance test replays recorded AWS Fargate results over local HTTP.
Responses are fixed files, independent of the submitted request. Task identity
differs from the client token. The server independently verifies SigV4 with
dummy local credentials and rejects unsigned requests. No AWS APIs are called.

## Provenance

The source is LocalStack's Apache-2.0 licensed AWS parity-test snapshots at commit
`2daa733b9c6d09f65b952e1ccd5f3fa56ff5e616`:

- [Recorded snapshots](https://github.com/localstack/localstack/blob/2daa733b9c6d09f65b952e1ccd5f3fa56ff5e616/tests/aws/services/stepfunctions/v2/services/test_ecs_task_service.snapshot.json)
- [Validation dates](https://github.com/localstack/localstack/blob/2daa733b9c6d09f65b952e1ccd5f3fa56ff5e616/tests/aws/services/stepfunctions/v2/services/test_ecs_task_service.validation.json)
- [Recording procedure](https://github.com/localstack/localstack/blob/2daa733b9c6d09f65b952e1ccd5f3fa56ff5e616/docs/testing/parity-testing/README.md)
- [License](https://github.com/localstack/localstack/blob/2daa733b9c6d09f65b952e1ccd5f3fa56ff5e616/LICENSE.txt)

LocalStack records these responses against AWS before replaying them locally.
The upstream snapshot SHA-256 is
`9fdd1ad6267a0908b341805e9ac0d78df173beacfe58d8a6d3a915b4ac752582`.
Clay retrieved this public data on 2026-10-06. Clay did not capture a deployed
cluster or run a LocalStack instance.

| File | Upstream extraction | Recorded date |
| --- | --- | --- |
| `run-task.capture.json` | `TestTaskServiceECS::test_run_task`, `get_execution_history.events`, `TaskSucceeded.taskSucceededEventDetails.output` | 2024-02-25 23:19:06 |
| `stopped-task.capture.json` | `TestTaskServiceECS::test_run_task_sync`, same event path | 2024-02-23 19:20:12 |

The capture files retain the extracted responses and upstream placeholders.
The corresponding replay JSON converts Step Functions' PascalCase member names
to ECS JSON member names. It removes SDK metadata, wraps the stopped task in a
DescribeTasks envelope, and substitutes fixed local ARNs and numeric timestamps
for anonymized placeholders. The recorded statuses, attachments, container
details, Fargate platform data, exit code and stop reason remain intact.
Both fixtures use a fixed Clay UUID for `startedBy`. The original stopped result
has `AWS Step Functions`; the original RunTask result omits that member.
These documented adaptations let Clay test its own identity filter without
generating a response from each request. StopTask reuses the recorded stopped
task in its task envelope. ListTasks responses use the same fixed recorded ARN.

`task-definition.example.json` is AWS's published DescribeTaskDefinition output
from [AWS CLI examples](https://github.com/aws/aws-cli/blob/961c4f8b9c1709c8389b83b44913f789ed1a9713/awscli/botocore/data/ecs/2014-11-13/examples-1.json),
`examples.DescribeTaskDefinition[0].output`, under Apache-2.0. The test confirms
that this multi-container definition is unsuitable for Clay. The separate
`task-definition.json` is an explicitly adapted admission fixture. It selects
one container with a pinned image, removes legacy links, uses awsvpc/Fargate,
4 vCPU and 8 GiB, and embeds Clay's shared worker runtime policy. It is not an
AWS recording. The launch and stopped task acceptance responses are recordings.

The existing generated fake remains useful for race and fault scenarios. This
replay adds independent recorded-response coverage. It does not prove live IAM,
networking, image delivery or a deployed reaper's timing.
