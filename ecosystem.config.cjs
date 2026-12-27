module.exports = {
  apps: [
    {
      name: "wavefront",
      script: "app.py",
      interpreter: ".venv/bin/python",
      cwd: __dirname,
      env: {
        ARMITAGE_RELEASE_SHA: process.env.DEPLOY_SHA || "",
        HOST: process.env.WAVEFRONT_HOST || "0.0.0.0",
        PORT: process.env.APP_PORT || "8002",
        FLASK_DEBUG: "0",
      },
    },
  ],
};
