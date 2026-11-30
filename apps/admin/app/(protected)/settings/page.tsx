import type { Metadata } from "next";
import { DeploymentSettingsForm } from "@/components/deployment-settings";
import { getDeploymentSettings } from "@/lib/settings-actions";

export const metadata: Metadata = {
  title: "Settings",
};

export default async function SettingsPage() {
  const settings = await getDeploymentSettings();
  return (
    <>
      <section className="page-heading" aria-labelledby="settings-title">
        <h1 id="settings-title">Settings</h1>
        <p>
          How this deployment takes new people. Only owners can change these.
        </p>
      </section>
      <DeploymentSettingsForm initial={settings} />
    </>
  );
}
