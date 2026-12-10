import mark from "../../src-tauri/icons/128x128@2x.png";

interface LogoProps {
   size?: number;
}

export function Logo({ size = 28 }: LogoProps) {
   return <img className="logo" src={mark} width={size} height={size} alt="PrismShade" draggable={false} />;
}
