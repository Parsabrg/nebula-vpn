import type { Metadata } from "next";
import { DeploymentSettingsForm } from "@/components/deployment-settings";
import { AlertsControl } from "@/components/alerts-control";
import { BackupsControl } from "@/components/backups-control";
import { MailControl } from "@/components/mail-control";
import { SettingCard } from "@/components/setting-card";
import { getAlertSettings } from "@/lib/alerts";
import { getBackupSettings } from "@/lib/backups";
import { getMailSettings } from "@/lib/mail";
import { getDeploymentSettings } from "@/lib/settings-actions";

export const metadata: Metadata = {
  title: "Settings",
};

const SECTIONS = [
  ["requests", "Account requests"],
  ["devices", "Devices"],
  ["dns-tunnel", "DNS tunnel"],
  ["email", "Email"],
  ["alerts", "Alerts"],
  ["backups", "Backups"],
] as const;

export default async function SettingsPage() {
  const [settings, mail, alerts, backups] = await Promise.all([
    getDeploymentSettings(),
    getMailSettings(),
    getAlertSettings(),
    getBackupSettings(),
  ]);
  return (
    <>
      <section className="page-heading" aria-labelledby="settings-title">
        <h1 id="settings-title">Settings</h1>
        <p>
          How this deployment takes new people, sends email, raises alerts and
          keeps backups. Only owners can change these.
        </p>
      </section>
      <nav className="section-links" aria-label="Settings sections">
        <ul>
          {SECTIONS.map(([id, name]) => (
            <li key={id}>
              <a href={`#${id}`}>{name}</a>
            </li>
          ))}
        </ul>
      </nav>
      <DeploymentSettingsForm initial={settings} />
      <SettingCard
        id="email"
        title="Email"
        intro="How sign-up confirmations, password resets and alerts are sent."
      >
        <MailControl initial={mail} />
      </SettingCard>
      <SettingCard
        id="alerts"
        title="Alerts"
        intro="Every server is checked every 20 minutes: services down, certificates about to expire, a door a stranger could use, and traffic nobody accounts for."
      >
        <AlertsControl initial={alerts} />
      </SettingCard>
      <SettingCard
        id="backups"
        title="Backups"
        intro="A backup is taken every night and kept on this server for 14 days. It is encrypted with your backup key first, so nobody holding a copy can read it."
      >
        <BackupsControl initial={backups} />
      </SettingCard>
    </>
  );
}
