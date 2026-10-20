import { cn } from "@/lib/utils";

type LogoProps = {
  className?: string;
};
// custom branding image (replaces the Frigate bird SVG); file lives in web/images/branding
export default function Logo({ className }: LogoProps) {
  return (
    <img
      src="/images/branding/custom-logo.png"
      alt="Logo"
      draggable={false}
      className={cn("object-contain", className)}
    />
  );
}
