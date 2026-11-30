"use server";

import { type ActionResult, toActionResult } from "@/lib/api/action-result";
import { apiFetch } from "@/lib/api/client";

/** Settings an owner changes here, for the whole deployment. */
export interface DeploymentSettings {
  accountRequestsEnabled: boolean;
  defaultDeviceLimit: number;
  newServerDnsTunnel: boolean;
}

interface SettingsBody {
  account_requests_enabled: boolean;
  default_device_limit: number;
  new_server_dns_tunnel: boolean;
}

const toSettings = (body: SettingsBody): DeploymentSettings => ({
  accountRequestsEnabled: body.account_requests_enabled,
  defaultDeviceLimit: body.default_device_limit,
  newServerDnsTunnel: body.new_server_dns_tunnel,
});

export async function getDeploymentSettings(): Promise<DeploymentSettings> {
  return toSettings(await apiFetch<SettingsBody>("/v1/admin/settings"));
}

export async function saveDeploymentSettings(
  settings: DeploymentSettings,
): Promise<ActionResult<DeploymentSettings>> {
  return toActionResult(
    apiFetch<SettingsBody>("/v1/admin/settings", {
      method: "POST",
      body: {
        account_requests_enabled: settings.accountRequestsEnabled,
        default_device_limit: settings.defaultDeviceLimit,
        new_server_dns_tunnel: settings.newServerDnsTunnel,
      },
    }).then(toSettings),
  );
}
