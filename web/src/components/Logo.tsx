import { cn } from "@/lib/utils";
// imported (not a "/images/..." string) so the build bundles the files; a plain string only works on
// the dev server and shows a broken image in the built UI
import customLogoAsset from "../../images/branding/custom-logo.png";
import customLogoDarkAsset from "../../images/branding/custom-logo-dark.png";

// The build writes these URLs as `/BASE_PATH/assets/...` in backticks, which nginx's sub_filter
// (it only rewrites "/BASE_PATH/assets/ in double quotes) misses -> 404. Resolve the placeholder
// here at runtime with the base path nginx injects as window.baseUrl.
const resolveAsset = (url: string) =>
  url.replace(/^\/BASE_PATH\//, window.baseUrl || "/");
const customLogo = resolveAsset(customLogoAsset);
const customLogoDark = resolveAsset(customLogoDarkAsset);

type LogoProps = {
  className?: string;
};
// custom branding image: the mindZen wordmark on a transparent background (aspect ~2.1:1).
// Light theme: original colours. Dark theme: same logo with the grey letters turned light
// (custom-logo-dark.png), so "Zen" / "thinking IT" stay readable. Tailwind dark mode = "class".
export default function Logo({ className }: LogoProps) {
  return (
    <>
      <img
        src={customLogo}
        alt="MindZen VMS"
        draggable={false}
        className={cn("object-contain dark:hidden", className)}
      />
      <img
        src={customLogoDark}
        alt="MindZen VMS"
        draggable={false}
        className={cn("hidden object-contain dark:block", className)}
      />
    </>
  );
}
