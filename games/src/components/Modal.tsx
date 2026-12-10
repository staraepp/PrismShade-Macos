import * as Dialog from "@radix-ui/react-dialog";
import { X } from "@phosphor-icons/react";
import { AnimatePresence, motion } from "motion/react";

interface ModalProps {
   open: boolean;
   onOpenChange: (open: boolean) => void;
   title: string;
   description?: string;
   wide?: boolean;
   children: React.ReactNode;
   footer?: React.ReactNode;
}

export function Modal({ open, onOpenChange, title, description, wide = false, children, footer }: ModalProps) {
   return (
      <Dialog.Root open={open} onOpenChange={onOpenChange}>
         <AnimatePresence>
            {open ? (
               <Dialog.Portal forceMount>
                  <Dialog.Overlay asChild forceMount>
                     <motion.div
                        className="overlay"
                        initial={{ opacity: 0 }}
                        animate={{ opacity: 1 }}
                        exit={{ opacity: 0 }}
                        transition={{ duration: 0.18 }}
                     />
                  </Dialog.Overlay>
                  <div className="modal-wrap">
                     <Dialog.Content asChild forceMount aria-describedby={description === undefined ? undefined : "modal-description"}>
                        <motion.div
                           className={`modal${wide ? " modal--wide" : ""}`}
                           initial={{ opacity: 0, y: 18, scale: 0.97 }}
                           animate={{ opacity: 1, y: 0, scale: 1 }}
                           exit={{ opacity: 0, y: 10, scale: 0.98 }}
                           transition={{ type: "spring", stiffness: 420, damping: 34 }}
                        >
                           <header className="modal__head">
                              <div>
                                 <Dialog.Title className="modal__title">{title}</Dialog.Title>
                                 {description !== undefined ? (
                                    <Dialog.Description id="modal-description" className="modal__text">
                                       {description}
                                    </Dialog.Description>
                                 ) : null}
                              </div>
                              <Dialog.Close className="icon-button" aria-label="Close">
                                 <X size={16} aria-hidden="true" />
                              </Dialog.Close>
                           </header>
                           <div className="modal__body">{children}</div>
                           {footer !== undefined ? <footer className="modal__foot">{footer}</footer> : null}
                        </motion.div>
                     </Dialog.Content>
                  </div>
               </Dialog.Portal>
            ) : null}
         </AnimatePresence>
      </Dialog.Root>
   );
}
