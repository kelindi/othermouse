// Browser snapshot envelope: built by capture.ts, consumed by the renderer.

export interface RelatedNode { targetIndex: number; text: string | null; idref: string | null }
export interface WireProperty { value: unknown; relatedNodes: RelatedNode[] }

export interface WireDom {
  bounds: [number, number, number, number] | null;
  identifier: string | null;
  className: string | null;
  declaredRole: string | null;
  hasAriaDescription: true | null;
  tagName: "input" | "select" | "textarea" | null;
}

export type NameSource = "contents" | "placeholder" | "relatedElement" | "attribute" | "value";

export interface WireNode {
  parentIndex: number;
  nodeID: string;
  role: string | null;
  chromeRole: string | null;
  name: string | null;
  nameSource: NameSource | null;
  description: string | null;
  value: string | number | boolean | null;
  properties: Record<string, WireProperty>;
  dom: WireDom | null;
  backendDOMNodeID: number | null;
  targetID: string | null;
  dialogTarget?: { dialogID: string; control: "accept" | "dismiss" | "prompt" };
}

export interface Envelope {
  capturedAt?: string;
  tab: { id: number; title: string | null; url: string | null; active: boolean };
  nodes: WireNode[];
  warnings: string[];
}

export const KEPT_PROPERTIES = new Set(
  ("atomic autocomplete busy checked controls describedby details disabled editable errormessage expanded flowto focusable " +
    "focused hasPopup invalid keyshortcuts labelledby level live modal multiline multiselectable orientation placeholder " +
    "pressed radiogroup relevant required roledescription selected settable url valuemax valuemin valuetext").split(" "),
);
