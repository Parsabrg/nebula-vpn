"use client";

import { useState } from "react";
import { formatBytes } from "@/lib/format-bytes";
import {
  type DailyTraffic,
  type TrafficDay,
  dayName,
  lastDays,
  scaleTop,
} from "@/lib/traffic-days";

const PERIODS = [7, 30, 90] as const;

const total = ({ traffic }: TrafficDay): number =>
  traffic ? traffic.uploaded + traffic.downloaded : 0;

/** Each day's traffic as bars, for one server or all of them together. */
export function TrafficChart({ data }: { data: DailyTraffic }) {
  const [period, setPeriod] = useState<number>(30);
  const [server, setServer] = useState("");
  const [picked, setPicked] = useState<string | null>(null);

  const days = lastDays(data, period, server);
  const top = scaleTop(Math.max(...days.map(total)));
  const sum = days.reduce((all, day) => all + total(day), 0);
  const unread = days.some((day) => day.traffic === null);
  const shown = days.find((day) => day.day === picked);
  const nameOf = (day: string) =>
    day === data.today ? `${dayName(day)} (so far)` : dayName(day);
  const summary = `${formatBytes(sum)} in the last ${period} days`;

  return (
    <>
      <div className="traffic-chart__controls">
        <div className="quick-filters" role="group" aria-label="Period">
          {PERIODS.map((count) => (
            <button
              key={count}
              type="button"
              aria-pressed={count === period}
              onClick={() => {
                setPeriod(count);
                setPicked(null);
              }}
            >
              {count} days
            </button>
          ))}
        </div>
        {data.servers.length > 1 ? (
          <div className="field">
            <select
              aria-label="Server"
              value={server}
              onChange={(event) => setServer(event.target.value)}
            >
              <option value="">All servers</option>
              {data.servers.map(({ id, name }) => (
                <option key={id} value={id}>
                  {name}
                </option>
              ))}
            </select>
          </div>
        ) : null}
      </div>

      {/* One line that always has something in it, so nothing below moves. */}
      <p className="traffic-chart__readout">
        {shown ? (
          shown.traffic ? (
            <>
              <strong>{formatBytes(total(shown))}</strong> on{" "}
              {nameOf(shown.day)}: {formatBytes(shown.traffic.downloaded)} down,{" "}
              {formatBytes(shown.traffic.uploaded)} up
            </>
          ) : (
            <>No data for {dayName(shown.day)}</>
          )
        ) : (
          <>
            <strong>{formatBytes(sum)}</strong> in the last {period} days
          </>
        )}
      </p>

      <div className="traffic-chart">
        <div className="traffic-chart__scale" aria-hidden="true">
          <span>{formatBytes(top)}</span>
          <span>{formatBytes(top / 2)}</span>
          <span>0</span>
        </div>
        <div
          className="traffic-chart__plot"
          role="img"
          aria-label={`Traffic per day: ${summary}. The table below has each day.`}
          onPointerLeave={() => setPicked(null)}
        >
          {days.map((day) => (
            <div
              key={day.day}
              className="traffic-chart__day"
              data-none={day.traffic ? undefined : ""}
              data-today={day.day === data.today ? "" : undefined}
              data-picked={day.day === picked ? "" : undefined}
              onPointerEnter={() => setPicked(day.day)}
              onPointerDown={() => setPicked(day.day)}
            >
              <span style={{ height: `${(total(day) / top) * 100}%` }} />
            </div>
          ))}
        </div>
        <div className="traffic-chart__dates" aria-hidden="true">
          <span>{dayName(days[0]?.day ?? data.today)}</span>
          <span>{dayName(data.today)}, so far</span>
        </div>
      </div>
      {unread ? (
        <p className="traffic-chart__note">Shaded days have no data.</p>
      ) : null}

      <details className="traffic-chart__table">
        <summary>Show as a table</summary>
        <table>
          <caption className="visually-hidden">Traffic per day, in UTC</caption>
          <thead>
            <tr>
              <th scope="col">Day</th>
              <th scope="col">Down</th>
              <th scope="col">Up</th>
            </tr>
          </thead>
          <tbody>
            {[...days].reverse().map((day) => (
              <tr key={day.day}>
                <th scope="row">{nameOf(day.day)}</th>
                {day.traffic ? (
                  <>
                    <td>{formatBytes(day.traffic.downloaded)}</td>
                    <td>{formatBytes(day.traffic.uploaded)}</td>
                  </>
                ) : (
                  <td colSpan={2}>No data</td>
                )}
              </tr>
            ))}
          </tbody>
        </table>
      </details>
    </>
  );
}
