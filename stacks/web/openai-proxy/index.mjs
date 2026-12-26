/* global fetch */

import { SSMClient, GetParameterCommand } from "@aws-sdk/client-ssm";

const openaiApiKeySecretName = process.env.SSM_OPENAI_AUTHORIZATION_PARAMETER;
const ssmClient = new SSMClient();
const getOpenAIParameterCommand = new GetParameterCommand({ "Name": openaiApiKeySecretName, WithDecryption: true });
const openAIAPIKey = await ssmClient.send(getOpenAIParameterCommand);

// The URL is public and the key is ours, so the function passes on only the
// request the data-contract creator makes (src/services/openai.rs in
// dashpay/data-contract-creator): one model, one message from the user, at
// most 4096 tokens back. Anything else is answered here and never reaches
// OpenAI. Without this anyone could run any model on the key, at any size.
// If the site changes what it sends, change these with it.
const MODELS = new Set(['gpt-4o']);
const MAX_TOKENS = 4096;
const MAX_BODY_BYTES = 64 * 1024;
const MAX_MESSAGES = 1;
const ROLES = new Set(['user']);

function refuse(statusCode, error) {
    console.log(`Refused: ${statusCode} ${error}`);
    return { statusCode, body: JSON.stringify({ error }) };
}

// The request to pass on, built from the caller's: only the fields named
// here, so a caller cannot add others (more answers per request, tools,
// another endpoint's options).
function passOn(raw) {
    if (typeof raw !== 'string' || raw.length === 0) return { error: 'no request body' };
    if (Buffer.byteLength(raw, 'utf8') > MAX_BODY_BYTES) return { error: 'request too large' };

    let asked;
    try {
        asked = JSON.parse(raw);
    } catch {
        return { error: 'request is not JSON' };
    }
    if (asked === null || typeof asked !== 'object' || Array.isArray(asked)) return { error: 'request is not an object' };
    if (!MODELS.has(asked.model)) return { error: 'model not allowed' };

    const messages = asked.messages;
    const fine = Array.isArray(messages) && messages.length > 0 && messages.length <= MAX_MESSAGES
        && messages.every((m) => m !== null && typeof m === 'object'
            && ROLES.has(m.role) && typeof m.content === 'string');
    if (!fine) return { error: 'messages must be one { role: "user", content } with text content' };

    const maxTokens = asked.max_tokens === undefined ? MAX_TOKENS : asked.max_tokens;
    if (!Number.isInteger(maxTokens) || maxTokens < 1 || maxTokens > MAX_TOKENS) return { error: `max_tokens must be 1 to ${MAX_TOKENS}` };

    const request = {
        model: asked.model,
        messages: messages.map((m) => ({ role: m.role, content: m.content })),
        max_tokens: maxTokens,
    };
    if (typeof asked.temperature === 'number' && asked.temperature >= 0 && asked.temperature <= 2) {
        request.temperature = asked.temperature;
    }
    return { request };
}

export async function handler(event) {
    // What is logged: that a request came, how large, and how it ended.
    // Not what was asked or answered, which is the visitor's.
    const method = event?.requestContext?.http?.method;
    if (method && method !== 'POST') return refuse(405, 'POST only');

    // A function URL hands over a body with a binary content type in base64.
    const raw = event.isBase64Encoded && event.body
        ? Buffer.from(event.body, 'base64').toString('utf8')
        : event.body;

    const { request, error } = passOn(raw);
    if (error) return refuse(400, error);

    const requestOptions = {
        method: 'POST',
        headers: {
            'Content-Type': 'application/json',
            Authorization: `Bearer ${openAIAPIKey.Parameter.Value}`
        },
        body: JSON.stringify(request)
    };

    try {
        console.log(`Sending request: ${request.model}, ${request.messages.length} message(s), ${requestOptions.body.length} characters`);
        const res = await fetch('https://api.openai.com/v1/chat/completions', requestOptions);
        const data = await res.json();

        // OpenAI's own status, so a caller can tell a 429 or a 400 from an answer.
        const response = {
            statusCode: res.status,
            body: JSON.stringify(data),
        };

        console.log(`Returning response: ${res.status}, ${response.body.length} characters`);

        return response;
    } catch (error) {
        console.error(error);
        return {
            statusCode: 500,
            body: JSON.stringify({ error: 'An error occurred' }),
        };
    }
}
