import type { Metadata } from "next";
import { DeploymentSettingsForm } from "@/components/deployment-settings";
import { AlertsControl } from "@/components/alerts-control";
import { MailControl } from "@/components/mail-control";
import { getAlertSettings } from "@/lib/alerts";
import { getMailSettings } from "@/lib/mail";
import { getDeploymentSettings } from "@/lib/settings-actions";

export const metadata: Metadata = {
  title: "Settings",
};

export default async function SettingsPage() {
  const [settings, mail, alerts] = await Promise.all([
    getDeploymentSettings(),
    getMailSettings(),
    getAlertSettings(),
  ]);
  return (
    <>
      <section className="page-heading" aria-labelledby="settings-title">
        <h1 id="settings-title">Settings</h1>
        <p>
          How this deployment takes new people. Only owners can change these.
        </p>
      </section>
      <DeploymentSettingsForm initial={settings} />
      <section className="status-card" aria-labelledby="mail-title">
        <h2 id="mail-title">Email</h2>
        <p>How sign-up confirmations, password resets and alerts are sent.</p>
        <MailControl initial={mail} />
      </section>
      <section className="status-card" aria-labelledby="alerts-title">
        <h2 id="alerts-title">Alerts</h2>
        <AlertsControl initial={alerts} />
      </section>
    </>
  );
}
