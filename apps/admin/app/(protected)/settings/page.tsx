import type { Metadata } from "next";
import { AdminAllowControl } from "@/components/admin-allow-control";
import { AdminEmailControl } from "@/components/admin-email-control";
import { DeploymentSettingsForm } from "@/components/deployment-settings";
import { AlertsControl } from "@/components/alerts-control";
import { BackupsControl } from "@/components/backups-control";
import { MailControl } from "@/components/mail-control";
import { SettingCard } from "@/components/setting-card";
import { SettingsNav } from "@/components/settings-nav";
import { type AdminAllow, getAdminAllow } from "@/lib/admin-allow";
import { getAdminEmail } from "@/lib/admin-email";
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
  ["daily-traffic", "Traffic per day"],
  ["email", "Email"],
  ["alerts", "Alerts"],
  ["backups", "Backups"],
  ["panel-access", "Panel access"],
  ["admin-email", "Admin email"],
] as const;

export default async function SettingsPage() {
  const [settings, mail, alerts, backups, adminEmail] = await Promise.all([
    getDeploymentSettings(),
    getMailSettings(),
    getAlertSettings(),
    getBackupSettings(),
    getAdminEmail(),
  ]);
  // The first server's agent answers this; Settings opens without it.
  let adminAllow: AdminAllow | null = null;
  try {
    adminAllow = await getAdminAllow();
  } catch {
    adminAllow = null;
  }
  return (
    <>
      <section className="page-heading" aria-labelledby="settings-title">
        <h1 id="settings-title">Settings</h1>
        <p>
          How this deployment takes new people, sends email, raises alerts and
          keeps backups. Only owners can change these.
        </p>
      </section>
      <div className="settings-layout">
        <SettingsNav sections={SECTIONS} />
        <div className="settings-sections">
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
          <SettingCard
            id="panel-access"
            title="Panel access"
            intro="Which addresses may open this panel and the admin API."
          >
            {adminAllow ? (
              <AdminAllowControl initial={adminAllow} />
            ) : (
              <p>
                The first server did not answer, so who may open the panel
                cannot be read now. Check it under Servers.
              </p>
            )}
          </SettingCard>
          <SettingCard
            id="admin-email"
            title="Admin email"
            intro="This deployment's contact address."
          >
            <AdminEmailControl initial={adminEmail} />
          </SettingCard>
        </div>
      </div>
    </>
  );
}
