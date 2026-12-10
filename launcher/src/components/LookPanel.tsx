import {
   ArrowCounterClockwise,
   CaretRight,
   CircleNotch,
   FloppyDisk,
   MagnifyingGlass,
   Plus,
   Warning,
   X,
} from "@phosphor-icons/react";
import { useCallback, useEffect, useRef, useState, type CSSProperties, type FormEvent } from "react";

import {
   addClipEffect,
   changeClipSetting,
   clipLookCatalog,
   clipLookSettings,
   saveClipLookAsPreset,
   setClipTechnique,
   type LookEffect,
   type LookSetting,
} from "../api";
import type { CatalogEffect } from "../api";
import { LookListing } from "../lookListing";
import { pickerChoices, type PickerChoice } from "../lookPicker";
import Toggle from "./Toggle";

// While an effect loads, the list is asked for again this often.
const LOADING_RETRY_MS = 400;

const AXES = ["X", "Y", "Z", "W"];
const CHANNELS = ["R", "G", "B", "A"];

interface LookPanelProps {
   // Changes whenever a look is set, so the panel lists that look's effects.
   look: number;
   // After each change reaches the renderer, so the frame and the clip's look follow.
   onChanged: () => void;
   onPresetSaved: () => void;
}

// A change for the renderer. Changes run one at a time in order, and a newer change to
// the same thing replaces one still waiting, so a drag sends its latest value.
interface Change {
   key: string;
   run: () => Promise<void>;
   // Whether the change alters the look, rather than only saving it.
   altersLook: boolean;
   // Whether the list is asked for again afterwards, for states the change moves.
   relists: boolean;
}

// The look's effects as the overlay's simple view lists them: a switch each, and their
// settings folded under them.
export default function LookPanel({ look, onChanged, onPresetSaved }: LookPanelProps) {
   const [effects, setEffects] = useState<LookEffect[] | null>(null);
   const [error, setError] = useState<string | null>(null);
   const [open, setOpen] = useState<Set<number>>(new Set());
   const [picking, setPicking] = useState(false);
   const queue = useRef<Change[]>([]);
   const running = useRef(false);
   const mounted = useRef(true);
   const changed = useRef(onChanged);
   const [listing] = useState(
      () =>
         new LookListing(
            clipLookSettings,
            (listed) => {
               setEffects(listed);
               setError(null);
            },
            (reason) => setError(String(reason)),
            LOADING_RETRY_MS,
         ),
   );

   changed.current = onChanged;

   const list = useCallback(() => listing.ask(), [listing]);

   useEffect(() => {
      mounted.current = true;
      queue.current = [];
      setEffects(null);
      setPicking(false);
      listing.restart();

      return () => {
         mounted.current = false;
         listing.close();
      };
   }, [look, listing]);

   // One effect's settings start open, where there is only one.
   useEffect(() => {
      if (effects !== null && effects.length === 1) {
         setOpen((current) => (current.size === 0 ? new Set([effects[0].technique]) : current));
      }
   }, [effects]);

   // Changes waiting when the panel closes still go, so the renderer ends with what
   // the panel last showed.
   const pump = useCallback(() => {
      if (running.current) {
         return;
      }

      const next = queue.current.shift();

      if (next === undefined) {
         return;
      }

      running.current = true;
      next
         .run()
         .then(() => {
            if (next.altersLook) {
               changed.current();
            }

            if (next.relists && mounted.current) {
               list();
            }
         })
         .catch((reason: unknown) => {
            if (mounted.current) {
               setError(String(reason));
               list();
            }
         })
         .finally(() => {
            running.current = false;
            pump();
         });
   }, [list]);

   const send = useCallback(
      (change: Change) => {
         const waiting = queue.current.findIndex((item) => item.key === change.key);

         if (waiting >= 0) {
            queue.current[waiting] = change;
         } else {
            queue.current.push(change);
         }

         pump();
      },
      [pump],
   );

   const updateSetting = (effect: number, variable: number, value: number[]) => {
      setEffects((current) =>
         current === null
            ? current
            : current.map((row) =>
                 row.effect !== effect || row.settings === null
                    ? row
                    : {
                         ...row,
                         settings: row.settings.map((setting) =>
                            setting.variable === variable ? { ...setting, value } : setting,
                         ),
                      },
              ),
      );
   };

   const changeSetting = (effect: number, setting: LookSetting, value: number[]) => {
      updateSetting(effect, setting.variable, value);
      send({
         key: `${effect}:${setting.variable}`,
         run: () => changeClipSetting(effect, setting.variable, value),
         altersLook: true,
         relists: false,
      });
   };

   const resetSetting = (effect: number, setting: LookSetting) => {
      updateSetting(effect, setting.variable, setting.default);
      send({
         key: `${effect}:${setting.variable}`,
         run: () => changeClipSetting(effect, setting.variable, null),
         altersLook: true,
         relists: false,
      });
   };

   const resetEffect = (effect: number) => {
      send({
         key: `${effect}:all`,
         run: () => changeClipSetting(effect, null, null),
         altersLook: true,
         relists: true,
      });
   };

   const switchTechnique = (technique: number, enabled: boolean) => {
      setEffects((current) =>
         current === null ? current : current.map((row) => (row.technique === technique ? { ...row, enabled } : row)),
      );
      send({
         key: `technique:${technique}`,
         run: () => setClipTechnique(technique, enabled),
         altersLook: true,
         relists: true,
      });
   };

   // A technique of an effect the renderer has loaded is turned on by name; an effect it
   // skipped is added whole, which loads it and turns its first technique on. Either joins
   // the list once the effect has loaded, which the listing waits for.
   const addEffect = (effect: number, technique: number | null) => {
      setPicking(false);
      send({
         key: technique === null ? `add:${effect}` : `technique:${technique}`,
         run: () =>
            (technique === null ? addClipEffect(effect) : setClipTechnique(technique, true)).then(() =>
               listing.expect(effect),
            ),
         altersLook: true,
         relists: true,
      });
   };

   const toggleOpen = (technique: number) => {
      setOpen((current) => {
         const next = new Set(current);

         if (!next.delete(technique)) {
            next.add(technique);
         }

         return next;
      });
   };

   return (
      <aside className="side-panel look-panel" aria-label="Effects in this look">
         <div className="side-panel-body">
            <div className="look-add">
               <button
                  type="button"
                  className="button look-add-button"
                  aria-expanded={picking}
                  onClick={() => setPicking((current) => !current)}
               >
                  <Plus size={14} weight="bold" aria-hidden />
                  Add an effect
               </button>
               {picking && <EffectPicker listed={effects ?? []} onPick={addEffect} onClose={() => setPicking(false)} />}
            </div>

            {effects === null && error === null && (
               <p className="look-panel-empty">
                  <CircleNotch className="spin" size={14} weight="bold" aria-hidden />
                  Listing the look's effects
               </p>
            )}
            {effects !== null && effects.length === 0 && (
               <p className="look-panel-empty">This look turns no effects on. Add one above.</p>
            )}

            {effects?.map((row) => {
               const hasSettings = row.settings !== null && row.settings.length > 0;
               const expanded = hasSettings && open.has(row.technique);

               return (
                  <section key={row.technique} className="look-effect">
                     <div className="look-effect-head">
                        <Toggle
                           label={`${row.label} on`}
                           checked={row.enabled}
                           onChange={(enabled) => switchTechnique(row.technique, enabled)}
                        />
                        <button
                           type="button"
                           className="look-effect-name"
                           aria-expanded={hasSettings ? expanded : undefined}
                           disabled={!hasSettings}
                           title={row.tooltip !== "" ? `${row.tooltip}\n${row.file}` : row.file}
                           onClick={() => toggleOpen(row.technique)}
                        >
                           <span className="look-effect-label">{row.label}</span>
                           {row.status === "loading" && row.enabled && (
                              <CircleNotch className="spin" size={13} weight="bold" aria-label="Loading" />
                           )}
                           {hasSettings && (
                              <CaretRight
                                 className={expanded ? "look-caret is-open" : "look-caret"}
                                 size={13}
                                 weight="bold"
                                 aria-hidden
                              />
                           )}
                        </button>
                     </div>

                     {row.status === "failed" && (
                        <p className="look-effect-problem" title={row.problem ?? undefined}>
                           <Warning size={13} weight="fill" aria-hidden />
                           {row.file} didn't load{row.problem !== null ? `: ${row.problem}` : "."}
                        </p>
                     )}

                     {expanded && row.settings !== null && (
                        <div className="look-settings">
                           <EffectSettings
                              settings={row.settings}
                              onChange={(setting, value) => changeSetting(row.effect, setting, value)}
                              onReset={(setting) => resetSetting(row.effect, setting)}
                           />
                           <button type="button" className="button look-reset-effect" onClick={() => resetEffect(row.effect)}>
                              <ArrowCounterClockwise size={14} aria-hidden />
                              Reset {row.label}
                           </button>
                        </div>
                     )}
                  </section>
               );
            })}

            {error !== null && <p className="action-error">{error}</p>}
         </div>

         <SaveAsPreset send={send} onSaved={onPresetSaved} />
      </aside>
   );
}

interface EffectPickerProps {
   // The techniques the look lists already, which the picker leaves out.
   listed: LookEffect[];
   // A technique of a loaded effect by id, or a whole effect with null.
   onPick: (effect: number, technique: number | null) => void;
   onClose: () => void;
}

// The techniques installed and not yet in the look, with a search box; as the overlay's
// Add popup, but listing effects the renderer has not loaded too, by file.
function EffectPicker({ listed, onPick, onClose }: EffectPickerProps) {
   const [catalog, setCatalog] = useState<CatalogEffect[] | null>(null);
   const [problem, setProblem] = useState<string | null>(null);
   const [filter, setFilter] = useState("");

   useEffect(() => {
      let open = true;

      clipLookCatalog()
         .then((effects) => open && setCatalog(effects))
         .catch((reason: unknown) => open && setProblem(String(reason)));

      return () => {
         open = false;
      };
   }, []);

   const candidates = pickerChoices(catalog ?? [], listed, filter);

   return (
      <div className="look-picker" role="dialog" aria-label="Effects to add">
         <div className="look-picker-search">
            <MagnifyingGlass size={14} aria-hidden />
            <input
               type="search"
               className="text-field"
               placeholder="Search effects"
               aria-label="Search effects"
               autoFocus
               spellCheck={false}
               value={filter}
               onChange={(event) => setFilter(event.target.value)}
               onKeyDown={(event) => {
                  if (event.key === "Escape") {
                     onClose();
                  }
               }}
            />
         </div>
         <div className="look-picker-list">
            {catalog === null && problem === null && (
               <p className="look-panel-empty">
                  <CircleNotch className="spin" size={14} weight="bold" aria-hidden />
                  Listing the installed effects
               </p>
            )}
            {problem !== null && <p className="action-error">{problem}</p>}
            {catalog !== null && candidates.length === 0 && (
               <p className="look-panel-empty">{catalog.length === 0 ? "No effects are installed." : "No other effects match."}</p>
            )}
            {candidates.map((choice) => (
               <PickerRow key={`${choice.effect.effect}:${choice.technique ?? "all"}`} choice={choice} onPick={onPick} />
            ))}
         </div>
      </div>
   );
}

function PickerRow({ choice, onPick }: { choice: PickerChoice; onPick: EffectPickerProps["onPick"] }) {
   const { effect } = choice;
   const failed = effect.status === "failed";
   const loading = effect.status === "loading";
   const reason = failed
      ? `${effect.file} didn't load${effect.problem !== null ? `: ${effect.problem}` : "."}`
      : choice.blocked !== ""
        ? choice.blocked
        : loading
          ? `${effect.file} is still loading.`
          : null;

   return (
      <button
         type="button"
         className="look-picker-item"
         disabled={reason !== null}
         title={reason ?? undefined}
         onClick={() => onPick(effect.effect, choice.technique)}
      >
         <span className="look-picker-file">{effect.file}</span>
         {choice.label !== "" && <span className="look-picker-techniques">{choice.label}</span>}
         {loading && <CircleNotch className="spin" size={12} weight="bold" aria-label="Loading" />}
         {failed && <Warning size={12} weight="fill" aria-hidden />}
      </button>
   );
}

interface EffectSettingsProps {
   settings: LookSetting[];
   onChange: (setting: LookSetting, value: number[]) => void;
   onReset: (setting: LookSetting) => void;
}

// A run of settings in one category, as ReShade groups them: a category that starts
// again later is a group of its own.
interface Group {
   category: string;
   closed: boolean;
   toggle: LookSetting | null;
   settings: LookSetting[];
}

function groupSettings(settings: LookSetting[]): Group[] {
   const groups: Group[] = [];

   for (const setting of settings) {
      let group = groups[groups.length - 1];

      if (group === undefined || group.category !== setting.category) {
         group = { category: setting.category, closed: setting.categoryClosed, toggle: null, settings: [] };
         groups.push(group);
      }

      if (setting.categoryToggle && group.toggle === null && setting.category !== "") {
         group.toggle = setting;
      } else {
         group.settings.push(setting);
      }
   }

   return groups;
}

function EffectSettings({ settings, onChange, onReset }: EffectSettingsProps) {
   return groupSettings(settings).map((group, index) => {
      const rows = group.settings.map((setting) => (
         <SettingRow key={setting.variable} setting={setting} onChange={onChange} onReset={onReset} />
      ));

      if (group.category === "") {
         return <div key={index}>{rows}</div>;
      }

      const shown = group.toggle === null || group.toggle.value[0] !== 0;

      return (
         <details key={index} className="look-category" open={!group.closed}>
            <summary>
               <CaretRight className="look-caret" size={12} weight="bold" aria-hidden />
               {group.category}
            </summary>
            {group.toggle !== null && (
               <SettingRow setting={group.toggle} onChange={onChange} onReset={onReset} />
            )}
            {shown && rows}
         </details>
      );
   });
}

interface SettingRowProps {
   setting: LookSetting;
   onChange: (setting: LookSetting, value: number[]) => void;
   onReset: (setting: LookSetting) => void;
}

function SettingRow({ setting, onChange, onReset }: SettingRowProps) {
   const id = `look-setting-${setting.variable}-${setting.name}`;
   const changed = setting.value.some((value, index) => !nearlyEqual(value, setting.default[index] ?? 0, setting));
   const canReset = changed && setting.resettable && setting.editable;
   const set = (value: number[]) => onChange(setting, value);

   return (
      <div className="look-setting">
         {setting.text !== "" && <p className="look-setting-text">{setting.text}</p>}
         <div className="look-setting-head">
            <label htmlFor={id} title={setting.tooltip !== "" ? setting.tooltip : undefined}>
               {setting.label}
            </label>
            {canReset && (
               <button
                  type="button"
                  className="look-reset"
                  aria-label={`Reset the ${setting.label} setting`}
                  title="Back to the effect's default"
                  onClick={() => onReset(setting)}
               >
                  <ArrowCounterClockwise size={12} weight="bold" aria-hidden />
               </button>
            )}
         </div>
         <fieldset className="look-control" disabled={!setting.editable}>
            <SettingControl id={id} setting={setting} onChange={set} />
         </fieldset>
      </div>
   );
}

// Compares values to the precision the setting's step shows, as the overlay does.
function nearlyEqual(value: number, other: number, setting: LookSetting): boolean {
   if (setting.type !== "float") {
      return value === other;
   }

   return Math.abs(value - other) < (setting.step ?? 0.001) * 0.75 + Number.EPSILON;
}

function decimalsFor(setting: LookSetting): number {
   const step = setting.step ?? 1;

   if (setting.type !== "float" || step >= 1) {
      return 0;
   }

   return Math.min(6, Math.ceil(-Math.log10(step) - 1e-9));
}

interface ControlProps {
   id: string;
   setting: LookSetting;
   onChange: (value: number[]) => void;
}

function SettingControl({ id, setting, onChange }: ControlProps) {
   const replace = (index: number, component: number) =>
      onChange(setting.value.map((value, at) => (at === index ? component : value)));

   if (setting.control === "list" && setting.items.length > 0) {
      return (
         <select id={id} className="select look-select" value={setting.value[0]} onChange={(event) => replace(0, Number(event.target.value))}>
            {setting.items.map((item, index) => (
               <option key={index} value={index}>
                  {item}
               </option>
            ))}
         </select>
      );
   }

   if (setting.control === "switch-list") {
      return (
         <select id={id} className="select look-select" value={setting.value[0] !== 0 ? 1 : 0} onChange={(event) => replace(0, Number(event.target.value))}>
            <option value={0}>Off</option>
            <option value={1}>On</option>
         </select>
      );
   }

   if (setting.control === "checkbox") {
      return (
         <div className="look-switches" id={id}>
            {setting.value.map((value, index) => (
               <span key={index} className="look-switch">
                  <Toggle
                     label={setting.items[index] ?? (setting.value.length > 1 ? `${setting.label} ${AXES[index]}` : setting.label)}
                     checked={value !== 0}
                     onChange={(on) => replace(index, on ? 1 : 0)}
                  />
                  {setting.value.length > 1 && <span>{setting.items[index] ?? AXES[index]}</span>}
               </span>
            ))}
         </div>
      );
   }

   const hdr = setting.value.slice(0, 3).some((value) => value > 1 || value < 0);

   if (setting.control === "color" && !hdr) {
      return <ColorControl id={id} setting={setting} onChange={onChange} />;
   }

   const slider = setting.control === "slider" || setting.control === "color";
   const names = setting.control === "color" ? CHANNELS : AXES;

   return (
      <div className="look-components">
         {setting.value.map((value, index) => {
            const label = setting.value.length > 1 ? `${setting.label} ${names[index]}` : setting.label;

            return (
               <div key={index} className="look-component">
                  {setting.value.length > 1 && <span className="look-axis">{names[index]}</span>}
                  {slider && (
                     <RangeInput setting={setting} value={value} label={label} onChange={(component) => replace(index, component)} />
                  )}
                  <NumberField
                     id={index === 0 ? id : undefined}
                     setting={setting}
                     value={value}
                     label={label}
                     onChange={(component) => replace(index, component)}
                  />
               </div>
            );
         })}
      </div>
   );
}

interface ComponentProps {
   setting: LookSetting;
   value: number;
   label: string;
   onChange: (value: number) => void;
}

// A slider over the setting's range. Values outside it, which presets can hold, show
// at the nearest end and stay as they are until the slider moves.
function RangeInput({ setting, value, label, onChange }: ComponentProps) {
   const min = setting.min ?? 0;
   const max = setting.max ?? 1;
   const shown = Math.min(max, Math.max(min, value));
   const fill = max > min ? ((shown - min) / (max - min)) * 100 : 0;

   return (
      <input
         type="range"
         className="range-input look-range"
         aria-label={label}
         min={min}
         max={max}
         step={setting.step ?? "any"}
         value={shown}
         style={{ "--range-fill": `${fill}%` } as CSSProperties}
         onChange={(event) => onChange(Number(event.target.value))}
      />
   );
}

// The value as a number, unclamped, as the overlay takes typed values.
function NumberField({ id, setting, value, label, onChange }: ComponentProps & { id?: string }) {
   const decimals = decimalsFor(setting);
   const formatted = value.toFixed(decimals);
   const [draft, setDraft] = useState(formatted);
   const [editing, setEditing] = useState(false);
   const whole = setting.type !== "float";

   return (
      <span className="look-number">
         <input
            id={id}
            type="text"
            inputMode={whole ? "numeric" : "decimal"}
            className="text-field"
            aria-label={label}
            value={editing ? draft : formatted}
            onFocus={() => {
               setDraft(formatted);
               setEditing(true);
            }}
            onBlur={() => setEditing(false)}
            onKeyDown={(event) => {
               if (event.key === "Enter") {
                  event.currentTarget.blur();
               }
            }}
            onChange={(event) => {
               const text = event.target.value;
               const number = Number(text);

               setDraft(text);

               if (text.trim() !== "" && Number.isFinite(number)) {
                  onChange(whole ? Math.trunc(number) : number);
               }
            }}
         />
         {setting.units.trim() !== "" && <span className="look-units">{setting.units.trim()}</span>}
      </span>
   );
}

function toHex(channels: number[]): string {
   return `#${channels
      .slice(0, 3)
      .map((channel) => Math.round(Math.min(1, Math.max(0, channel)) * 255).toString(16).padStart(2, "0"))
      .join("")}`;
}

function ColorControl({ id, setting, onChange }: ControlProps) {
   const alpha = setting.value.length === 4 ? setting.value[3] : null;

   return (
      <div className="look-color">
         <input
            id={id}
            type="color"
            className="look-swatch"
            value={toHex(setting.value)}
            onChange={(event) => {
               const hex = event.target.value;
               const rgb = [1, 3, 5].map((start) => parseInt(hex.slice(start, start + 2), 16) / 255);

               onChange(alpha === null ? rgb : [...rgb, alpha]);
            }}
         />
         <span className="look-color-value">{toHex(setting.value).toUpperCase()}</span>
         {alpha !== null && (
            <RangeInput
               setting={{ ...setting, min: 0, max: 1, step: 0.01 }}
               value={alpha}
               label={`${setting.label} opacity`}
               onChange={(value) => onChange([...setting.value.slice(0, 3), value])}
            />
         )}
      </div>
   );
}

interface SaveAsPresetProps {
   send: (change: Change) => void;
   onSaved: () => void;
}

// Writes the look, with its changes, as a new preset beside the devs' others, after the
// changes still on their way.
function SaveAsPreset({ send, onSaved }: SaveAsPresetProps) {
   const [naming, setNaming] = useState(false);
   const [name, setName] = useState("");
   const [busy, setBusy] = useState(false);
   const [saved, setSaved] = useState<string | null>(null);
   const [problem, setProblem] = useState<string | null>(null);

   const save = (event: FormEvent) => {
      event.preventDefault();

      const chosen = name.trim();

      if (chosen === "") {
         return;
      }

      setBusy(true);
      setProblem(null);
      send({
         key: "save-as",
         run: () =>
            saveClipLookAsPreset(chosen)
               .then(() => {
                  setSaved(chosen);
                  setNaming(false);
                  setName("");
                  onSaved();
               })
               .catch((reason: unknown) => setProblem(String(reason)))
               .finally(() => setBusy(false)),
         altersLook: false,
         relists: false,
      });
   };

   return (
      <footer className="side-panel-footer">
         {naming ? (
            <form className="look-save-form" noValidate onSubmit={save}>
               <input
                  className="text-field"
                  type="text"
                  placeholder="Preset name"
                  aria-label="The new preset's name"
                  aria-invalid={problem !== null}
                  aria-describedby={problem !== null ? "look-save-problem" : undefined}
                  spellCheck={false}
                  autoFocus
                  value={name}
                  disabled={busy}
                  onChange={(event) => {
                     setName(event.target.value);
                     setProblem(null);
                  }}
                  onKeyDown={(event) => {
                     if (event.key === "Escape") {
                        setNaming(false);
                     }
                  }}
               />
               <button type="submit" className="button button-primary" disabled={busy || name.trim() === ""}>
                  Save
               </button>
               <button
                  type="button"
                  className="button button-icon"
                  aria-label="Cancel"
                  onClick={() => {
                     setNaming(false);
                     setProblem(null);
                  }}
               >
                  <X size={15} aria-hidden />
               </button>
            </form>
         ) : (
            <button
               type="button"
               className="button look-save"
               onClick={() => {
                  setSaved(null);
                  setNaming(true);
               }}
            >
               <FloppyDisk size={15} aria-hidden />
               Save as preset
            </button>
         )}
         {saved !== null && !naming && (
            <p className="look-saved" role="status">
               Saved as {saved}. It's in the presets list, in game too.
            </p>
         )}
         {problem !== null && (
            <p id="look-save-problem" className="action-error" role="alert">
               {problem}
            </p>
         )}
      </footer>
   );
}
