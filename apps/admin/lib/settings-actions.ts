"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";

/** Settings an owner changes here, for the whole deployment. */
export interface DeploymentSettings {
  accountRequestsEnabled: boolean;
  defaultDeviceLimit: number;
  newServerDnsTunnel: boolean;
  /** Whether each server's traffic per day is kept. */
  dailyTraffic: boolean;
}

interface SettingsBody {
  account_requests_enabled: boolean;
  default_device_limit: number;
  new_server_dns_tunnel: boolean;
  daily_traffic: boolean;
}

const toSettings = (body: SettingsBody): DeploymentSettings => ({
  accountRequestsEnabled: body.account_requests_enabled,
  defaultDeviceLimit: body.default_device_limit,
  newServerDnsTunnel: body.new_server_dns_tunnel,
  dailyTraffic: body.daily_traffic,
});

export async function getDeploymentSettings(): Promise<DeploymentSettings> {
  return toSettings(await apiFetch<SettingsBody>("/v1/admin/settings"));
}

/** [dailyTraffic] only from its own switch: turning it off deletes what was
 * kept, and a page left open must not do that while saving something else. */
export async function saveDeploymentSettings(
  settings: DeploymentSettings,
  dailyTraffic?: boolean,
): Promise<ActionResult<DeploymentSettings>> {
  return toActionResult(
    apiFetch<SettingsBody>("/v1/admin/settings", {
      method: "POST",
      body: {
        account_requests_enabled: settings.accountRequestsEnabled,
        default_device_limit: settings.defaultDeviceLimit,
        new_server_dns_tunnel: settings.newServerDnsTunnel,
        ...(dailyTraffic === undefined ? {} : { daily_traffic: dailyTraffic }),
      },
    }).then(toSettings),
  );
}
