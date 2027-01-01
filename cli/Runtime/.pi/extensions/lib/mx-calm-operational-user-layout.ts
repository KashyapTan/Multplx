// Pi's transcript owner adds the ordinary-user spacer and row together.
// Hide the stock components so their message metadata and history stay intact.
import {
  InteractiveMode,
  UserMessageComponent,
} from "@earendil-works/pi-coding-agent";
import { Spacer, type Component } from "@earendil-works/pi-tui";
import { calmPresentationHides } from "./mx-calm-visibility.ts";
import { classifyMultplxCurrentOperationalText } from "./mx-operational-input.ts";

type UserMessageLike = {
  role: string;
  content: unknown;
};
type AddMessageOptions = {
  populateHistory?: boolean;
};
type InteractiveModePresentation = {
  chatContainer: {
    children: Component[];
  };
  getUserMessageText(message: UserMessageLike): string;
};
type InteractiveModePrototype = {
  addMessageToChat(
    this: InteractiveModePresentation,
    message: UserMessageLike,
    options?: AddMessageOptions,
  ): void;
};
type CalmOperationalUserLayoutPatch = {
  hidesOperationalInput: () => boolean;
  isOperationalInput: (text: string) => boolean;
};

const CALM_OPERATIONAL_USER_LAYOUT_PATCH = Symbol.for(
  "multplx:calm-operational-user-layout:pi-0.81.1",
);
// Reuse an already-installed historical patch on extension reload.
const LEGACY_LAYOUT_PATCH = Symbol.for("broker:calm-operational-user-layout:pi-0.81.1");
const LEGACY_CALM_OPERATIONAL_PREFIX = "\u2063Supervisor escalate (";

function contentIsTextOnly(content: unknown): boolean {
  if (typeof content === "string") return true;
  if (!Array.isArray(content) || content.length === 0) return false;
  return content.every(
    (block) =>
      typeof block === "object" &&
      block !== null &&
      (block as { type?: unknown }).type === "text" &&
      typeof (block as { text?: unknown }).text === "string",
  );
}

export function installCalmOperationalUserLayout(): void {
  const registry = globalThis as typeof globalThis & {
    [key: symbol]: CalmOperationalUserLayoutPatch | undefined;
  };
  const hidesOperationalInput = (): boolean => calmPresentationHides("synthetic-user");
  const isOperationalInput = (text: string): boolean => {
    if (!text.includes("\u2063")) return false;
    return (
      classifyMultplxCurrentOperationalText(text) !== undefined ||
      text.startsWith(LEGACY_CALM_OPERATIONAL_PREFIX)
    );
  };
  const installed = registry[CALM_OPERATIONAL_USER_LAYOUT_PATCH] ?? registry[LEGACY_LAYOUT_PATCH];
  if (installed) {
    registry[CALM_OPERATIONAL_USER_LAYOUT_PATCH] = installed;
    installed.hidesOperationalInput = hidesOperationalInput;
    installed.isOperationalInput = isOperationalInput;
    return;
  }

  const patch: CalmOperationalUserLayoutPatch = {
    hidesOperationalInput,
    isOperationalInput,
  };
  const prototype = InteractiveMode.prototype as unknown as InteractiveModePrototype;
  const originalAddMessageToChat = prototype.addMessageToChat;
  if (typeof originalAddMessageToChat !== "function") {
    throw new Error("Multplx Calm requires Pi InteractiveMode.addMessageToChat");
  }

  prototype.addMessageToChat = function (
    message: UserMessageLike,
    options?: AddMessageOptions,
  ): void {
    if (message.role !== "user" || !contentIsTextOnly(message.content)) {
      originalAddMessageToChat.call(this, message, options);
      return;
    }

    const text = this.getUserMessageText(message);
    if (!text || !patch.isOperationalInput(text)) {
      originalAddMessageToChat.call(this, message, options);
      return;
    }

    const previous = this.chatContainer.children.length;
    originalAddMessageToChat.call(this, message, options);
    const added = this.chatContainer.children.slice(previous);
    const user = added.at(-1);
    const spacer = added[0];
    if (!(user instanceof UserMessageComponent) || !(added.length === 1 || added.length === 2 && spacer instanceof Spacer)) return;
    for (const component of added) {
      const render = component.render.bind(component);
      component.render = (width) => patch.hidesOperationalInput() ? [] : render(width);
    }
  };

  registry[CALM_OPERATIONAL_USER_LAYOUT_PATCH] = patch;
}
