import { useMemo } from "react";
import useSWR from "swr";
import { useWs } from "@/api/ws";
import { cn } from "@/lib/utils";
import {
  CustomClassificationModelConfig,
  FrigateConfig,
} from "@/types/frigateConfig";

// Live badges for state classification models (e.g. "Door closed") on a camera tile.
//
// The backend publishes a verified state change on the `<camera>/classification/<model>`
// topic (websocket + MQTT). That message is not retained, so on page load the last known
// state is taken from the newest confident picture the model saved in its train folder:
// file names look like `none-none-<timestamp>-<state>-<score>.webp`.

const IMAGE_EXT = /\.(webp|png|jpe?g)$/i;

function latestStateFromTrainImages(
  files: string[] | undefined,
  threshold: number,
): string | null {
  if (!files?.length) {
    return null;
  }

  let latest: { timestamp: number; state: string } | null = null;

  for (const file of files) {
    const parts = file.replace(IMAGE_EXT, "").split("-");

    if (parts.length < 5) {
      continue;
    }

    const timestamp = parseFloat(parts[2]);
    const score = parseFloat(parts[parts.length - 1]);
    const state = parts.slice(3, -1).join("-");

    if (
      !state ||
      state === "unknown" ||
      Number.isNaN(timestamp) ||
      Number.isNaN(score) ||
      score < threshold
    ) {
      continue;
    }

    if (!latest || timestamp > latest.timestamp) {
      latest = { timestamp, state };
    }
  }

  return latest?.state ?? null;
}

function stateColor(state: string): string {
  if (/open/i.test(state)) {
    return "bg-amber-500/90 text-white";
  }

  if (/close|shut/i.test(state)) {
    return "bg-green-600/90 text-white";
  }

  return "bg-gray-500/90 text-white";
}

function StateBadge({
  camera,
  model,
}: {
  camera: string;
  model: CustomClassificationModelConfig;
}) {
  const { value } = useWs(`${camera}/classification/${model.name}`, "");
  const { data: trainImages } = useSWR<string[]>(
    `classification/${encodeURIComponent(model.name)}/train`,
    { revalidateOnFocus: false },
  );

  const liveState =
    typeof value.payload === "string" && value.payload.length > 0
      ? value.payload
      : null;
  const state =
    liveState ?? latestStateFromTrainImages(trainImages, model.threshold);

  if (!state) {
    return null;
  }

  // labels such as "Door closed" already name the model; otherwise prefix it
  const text = state.toLowerCase().startsWith(model.name.toLowerCase())
    ? state
    : `${model.name}: ${state}`;

  return (
    <div
      className={cn(
        "rounded-md px-2 py-0.5 text-xs font-medium shadow-md",
        stateColor(state),
      )}
      title={`${model.name} (state classification)`}
    >
      {text}
    </div>
  );
}

export default function StateClassificationBadges({
  camera,
  className,
}: {
  camera: string;
  className?: string;
}) {
  const { data: config } = useSWR<FrigateConfig>("config", {
    revalidateOnFocus: false,
  });

  const models = useMemo(
    () =>
      Object.values(config?.classification?.custom ?? {}).filter(
        (model) =>
          model.enabled && model.state_config?.cameras?.[camera] !== undefined,
      ),
    [config, camera],
  );

  if (models.length === 0) {
    return null;
  }

  return (
    <div className={cn("flex flex-wrap justify-end gap-1", className)}>
      {models.map((model) => (
        <StateBadge key={model.name} camera={camera} model={model} />
      ))}
    </div>
  );
}
