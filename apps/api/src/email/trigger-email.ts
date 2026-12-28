import { render } from '@react-email/render';
import { idempotencyKeys, tasks } from '@trigger.dev/sdk';
import type { ReactElement } from 'react';
import type { EmailChannel, sendEmailTask } from '../trigger/email/send-email';
import { resend, type EmailAttachment } from './resend';

type TriggerEmailFlags = {
  marketing?: boolean;
  system?: boolean;
  trustPortal?: boolean;
};

function resolveChannel(flags: TriggerEmailFlags): EmailChannel {
  if (flags.trustPortal) return 'trustPortal';
  if (flags.marketing) return 'marketing';
  if (flags.system) return 'system';
  return 'default';
}

async function sendDirect(
  params: {
    to: string;
    subject: string;
    cc?: string | string[];
    scheduledAt?: string;
    attachments?: EmailAttachment[];
  },
  html: string,
  channel: EmailChannel,
): Promise<{ id: string }> {
  if (!resend) throw new Error('Resend not initialized - missing API key');
  const from =
    (channel === 'trustPortal'
      ? (process.env.RESEND_FROM_TRUST_PORTAL ?? process.env.RESEND_FROM_SYSTEM)
      : channel === 'marketing'
        ? process.env.RESEND_FROM_MARKETING
        : channel === 'system'
          ? process.env.RESEND_FROM_SYSTEM
          : process.env.RESEND_FROM_DEFAULT) ??
    process.env.RESEND_FROM_SYSTEM ??
    process.env.RESEND_FROM_DEFAULT;
  if (!from) throw new Error('Missing FROM address in environment variables');
  const { data, error } = await resend.emails.send({
    from,
    to: process.env.RESEND_TO_TEST ?? params.to,
    cc: params.cc,
    subject: params.subject,
    html,
    scheduledAt: params.scheduledAt,
    attachments: params.attachments?.map((att) => ({
      filename: att.filename,
      content: att.content,
      contentType: att.contentType,
    })),
  });
  if (error) throw new Error(`Failed to send email: ${error.message}`);
  return { id: data?.id ?? 'direct' };
}

export async function triggerEmail(params: {
  to: string;
  subject: string;
  react: ReactElement;
  marketing?: boolean;
  system?: boolean;
  trustPortal?: boolean;
  cc?: string | string[];
  scheduledAt?: string;
  attachments?: EmailAttachment[];
  idempotencyKey?: string;
}): Promise<{ id: string }> {
  try {
    const html = await render(params.react);

    const channel = resolveChannel(params);

    // Self-hosted without Trigger.dev: send straight through Resend. Opt-in so
    // the default (Trigger.dev) behaviour is unchanged.
    if (process.env.EMAIL_DIRECT_SEND === 'true') {
      return await sendDirect(params, html, channel);
    }
    // A worker's raw keys default to its run scope. These keys must survive
    // retries and separate submissions for the same pending request.
    const idempotencyKey = params.idempotencyKey
      ? await idempotencyKeys.create(params.idempotencyKey, { scope: 'global' })
      : undefined;

    const handle = await tasks.trigger<typeof sendEmailTask>(
      'send-email',
      {
        to: params.to,
        subject: params.subject,
        html,
        channel,
        cc: params.cc,
        scheduledAt: params.scheduledAt,
        attachments: params.attachments?.map((att) => ({
          filename: att.filename,
          content:
            typeof att.content === 'string'
              ? att.content
              : att.content.toString('base64'),
          contentType: att.contentType,
        })),
      },
      idempotencyKey
        ? {
            idempotencyKey,
            idempotencyKeyTTL: '7d',
          }
        : undefined,
    );

    return { id: handle.id };
  } catch (error) {
    console.error('[triggerEmail] Failed to trigger email task', {
      to: params.to,
      subject: params.subject,
      error: error instanceof Error ? error.message : String(error),
    });
    throw error;
  }
}
