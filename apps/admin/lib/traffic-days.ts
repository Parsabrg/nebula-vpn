export interface DailyTraffic {
  enabled: boolean;
  /** The UTC day still being counted, as "2026-12-29". */
  today: string;
  servers: { id: string; name: string }[];
  items: {
    day: string;
    serverId: string;
    uploaded: number;
    downloaded: number;
  }[];
}

export interface TrafficDay {
  day: string;
  /** Null when no server was read that day, which is not the same as zero. */
  traffic: { uploaded: number; downloaded: number } | null;
}

const DAY_MS = 86_400_000;

/** The last [count] days up to today, oldest first, for one server or all. */
export function lastDays(
  data: DailyTraffic,
  count: number,
  serverId: string,
): TrafficDay[] {
  const end = Date.parse(`${data.today}T00:00:00Z`);
  const days = new Map<string, TrafficDay>();
  for (let ago = count - 1; ago >= 0; ago -= 1) {
    const day = new Date(end - ago * DAY_MS).toISOString().slice(0, 10);
    days.set(day, { day, traffic: null });
  }
  for (const item of data.items) {
    const day = days.get(item.day);
    if (!day || (serverId && item.serverId !== serverId)) {
      continue;
    }
    day.traffic = {
      uploaded: (day.traffic?.uploaded ?? 0) + item.uploaded,
      downloaded: (day.traffic?.downloaded ?? 0) + item.downloaded,
    };
  }
  return [...days.values()];
}

/** The top of the scale: the next 1, 2, 5, 10... of the unit [bytes] is in. */
export function scaleTop(bytes: number): number {
  const unit = 1024 ** Math.floor(Math.log2(Math.max(bytes, 1024)) / 10);
  const step = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1024].find(
    (candidate) => candidate * unit >= bytes,
  );
  return (step ?? 1024) * unit;
}

const DAY = new Intl.DateTimeFormat("en-GB", {
  day: "numeric",
  month: "short",
  timeZone: "UTC",
});

export const dayName = (day: string): string =>
  DAY.format(new Date(`${day}T00:00:00Z`));
